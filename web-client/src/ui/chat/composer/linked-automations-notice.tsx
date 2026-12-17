import type { Address } from "../../../protocol/boundary";
import { followChatRequest, type LinkedAutomations } from "../../../workspace/linked-automations";
import { useMutation } from "../../remote-operations";
import { useRun, useWorkspace } from "../../workspace-context";

export function LinkedAutomationsNotice({
  linked,
  address,
}: {
  linked: LinkedAutomations;
  address: Address;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const adoption = useMutation(workspace.featureTransport(linked.owner), "automations:follow-chat");
  const { pinned } = linked;
  const follow = () =>
    run(async () => {
      const names = new Intl.ListFormat(undefined).format(pinned.map((rule) => rule.name || rule.id));
      if (
        !window.confirm(
          `Make ${names} follow this chat’s model? Their own model choice is replaced, and later chat changes apply to them.`,
        )
      )
        return;
      const header = await workspace.resolveSwitchHeader(address);
      if (!header) throw new Error("This chat can’t share its model with automations");
      await adoption.run(
        "automations/set",
        followChatRequest(header, linked.gatewayHost, pinned, crypto.randomUUID()),
      );
      workspace.automationsFollowed(pinned.map((rule) => rule.id));
    });
  return (
    <div className="composer-notice neutral">
      <span>{linked.summary}</span>
      {pinned.length > 0 && (
        <button type="button" disabled={adoption.pending !== undefined} onClick={follow}>
          {pinned.length === 1 ? "Make it follow" : "Make them follow"}
        </button>
      )}
    </div>
  );
}
