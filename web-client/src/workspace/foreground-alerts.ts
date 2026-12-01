import { type Address, addressKey } from "../protocol/boundary";

export type ForegroundAlert = Readonly<{
  id: string;
  address: Address;
  outcome: "success" | "failure" | "question";
  title: string;
  body: string;
}>;

const ledgerLimit = 256;

export class ForegroundAlerts {
  private readonly ledger = new Set<string>();
  private alert?: ForegroundAlert;
  constructor(private readonly publish: () => void) {}
  get current(): ForegroundAlert | undefined {
    return this.alert;
  }
  admits(event: string, address: Address): boolean {
    return !this.ledger.has(`${addressKey(address)}\u0000${event}`);
  }
  present(event: string, alert: Omit<ForegroundAlert, "id">) {
    const id = `${addressKey(alert.address)}\u0000${event}`;
    if (this.ledger.has(id)) return;
    this.ledger.add(id);
    while (this.ledger.size > ledgerLimit) this.ledger.delete(this.ledger.values().next().value as string);
    this.alert = { ...alert, id };
    this.publish();
  }
  dismiss(id: string) {
    if (this.alert?.id !== id) return;
    this.alert = undefined;
    this.publish();
  }
  dismissConversation(address: Address) {
    if (this.alert && addressKey(this.alert.address) === addressKey(address)) this.dismiss(this.alert.id);
  }
}
