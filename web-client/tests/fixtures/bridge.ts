import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

export class Bridge {
  private child?: Bun.Subprocess<"ignore", "pipe", "pipe">;
  private constructor(
    readonly directory: string,
    readonly origin: string,
    private readonly environment: Record<string, string>,
  ) {}

  static async start(
    host: { id: string; port?: number; token: string },
    environment: Record<string, string> = {},
  ) {
    const directory = await mkdtemp(join(tmpdir(), "remotecoder-bridge-"));
    const probe = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response() });
    const port = probe.port;
    await probe.stop(true);
    const bridge = new Bridge(directory, `http://127.0.0.1:${port}`, environment);
    const tokenFile = join(directory, "gateway-token");
    await writeFile(tokenFile, host.token, { mode: 0o600 });
    await mkdir(join(directory, "assets"));
    await writeFile(join(directory, "assets", "index.html"), "<html>Isolated Swift assets</html>");
    await writeFile(
      join(directory, "hosts.json"),
      JSON.stringify([
        { id: host.id, name: "Fixture", cwd: "/tmp", url: `http://127.0.0.1:${host.port}`, tokenFile },
      ]),
    );
    await bridge.launch();
    return bridge;
  }

  async restart(accessKeyFile = "") {
    await this.stop();
    await this.launch(accessKeyFile);
  }

  async createSession() {
    const response = await fetch(`${this.origin}/api/session`, {
      method: "POST",
      headers: { Origin: this.origin },
    });
    const cookie = response.headers.get("set-cookie")?.split(";")[0];
    if (!cookie) throw new Error("Browser session was not created");
    return cookie;
  }

  async dispose() {
    await this.stop();
    await rm(this.directory, { recursive: true, force: true });
  }

  private async launch(accessKeyFile = "") {
    const child = Bun.spawn([process.execPath, resolve(import.meta.dir, "../../server/index.ts")], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
      env: {
        ...process.env,
        RC_WEB_PORT: new URL(this.origin).port,
        RC_WEB_BIND: "127.0.0.1",
        RC_WEB_ORIGIN: this.origin,
        RC_WEB_CONFIG: join(this.directory, "hosts.json"),
        RC_WEB_FIXTURE: "0",
        RC_WEB_ACCESS_KEY_FILE: accessKeyFile,
        RC_WEB_STATIC_DIR: join(this.directory, "assets"),
        ...this.environment,
      },
    });
    this.child = child;
    const reader = child.stdout.getReader();
    const ready = await reader.read();
    reader.releaseLock();
    if (!new TextDecoder().decode(ready.value).includes("RemoteCoder browser client"))
      throw new Error(await new Response(child.stderr).text());
  }

  private async stop() {
    this.child?.kill("SIGTERM");
    await this.child?.exited;
  }
}
