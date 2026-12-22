import { type ExecutionTarget, sameBinding } from "../execution-context";
import { type Address, addressKey, identifier, object, string } from "../protocol/boundary";

export type AutomationChat = Readonly<{ gatewayHost: string; threadId: string }>;
export type LinkedRule = Readonly<{ id: string; address: Address }>;

export function automationChat(value: unknown): AutomationChat | undefined {
  if (value == null) return undefined;
  const chat = object(value);
  return { gatewayHost: string(chat.gateway_host), threadId: identifier(chat.thread_id) };
}

const ruleLimit = 500;

export class LinkedAutomationIndex {
  private owner?: ExecutionTarget;
  private readonly rules = new Map<string, Address>();
  record(owner: ExecutionTarget, rules: readonly LinkedRule[]) {
    if (!this.owner || !sameBinding(this.owner, owner)) this.rules.clear();
    this.owner = owner;
    for (const { id, address } of rules) {
      this.rules.delete(id);
      this.rules.set(id, address);
    }
    for (const oldest of this.rules.keys()) {
      if (this.rules.size <= ruleLimit) break;
      this.rules.delete(oldest);
    }
  }
  count(address: Address) {
    const key = addressKey(address);
    return [...this.rules.values()].filter((rule) => addressKey(rule) === key).length;
  }
}
