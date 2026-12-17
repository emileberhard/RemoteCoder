import { type ExecutionTarget, sameBinding } from "../execution-context";
import { type Address, addressKey, identifier, object, string } from "../protocol/boundary";
import type { SwitchHeader } from "../protocol/conversation-switching";

export type AutomationChat = Readonly<{
  gatewayHost: string;
  threadId: string;
  followsChat: boolean;
  overridesChat: boolean;
}>;
export type LinkedRule = Readonly<{
  id: string;
  revision: number;
  name?: string;
  chat: AutomationChat;
  address: Address;
}>;
export type LinkedAutomations = Readonly<{
  owner: ExecutionTarget;
  gatewayHost: string;
  following: number;
  pinned: readonly LinkedRule[];
  summary: string;
}>;
type RuleRevision = Readonly<{ id: string; revision: number }>;

export function automationChat(value: unknown): AutomationChat | undefined {
  if (value == null) return undefined;
  const chat = object(value);
  return {
    gatewayHost: string(chat.gateway_host),
    threadId: identifier(chat.thread_id),
    followsChat: chat.follow_chat === true,
    overridesChat: chat.override === true,
  };
}

export function followChatRequest(
  header: SwitchHeader,
  gatewayHost: string,
  rules: readonly RuleRevision[],
  requestId: string,
) {
  const [primary] = rules;
  if (!primary) throw new Error("Choose an automation to follow this chat");
  return {
    id: primary.id,
    expectedRevision: primary.revision,
    requestId,
    data: {
      follow_chat: {
        thread_id: header.threadId,
        gateway_host: gatewayHost,
        revision: header.revision,
        rules: Object.fromEntries(rules.map((rule) => [rule.id, rule.revision])),
      },
    },
  };
}

export function pinnedTo<T extends { id: string; chat?: AutomationChat }>(
  rules: readonly T[],
  chat: AutomationChat,
) {
  return rules.filter(
    (rule) =>
      rule.chat?.overridesChat === true &&
      rule.chat.gatewayHost === chat.gatewayHost &&
      rule.chat.threadId === chat.threadId,
  );
}

function summary(following: number, pinned: number) {
  return [
    following > 0
      ? `${following} automation${following === 1 ? " follows" : "s follow"} this chat`
      : undefined,
    pinned > 0 ? `${pinned} keep${pinned === 1 ? "s its" : " their"} own model` : undefined,
  ]
    .filter(Boolean)
    .join(" · ");
}

const ruleLimit = 500;

export class LinkedAutomationIndex {
  private owner?: ExecutionTarget;
  private readonly rules = new Map<string, LinkedRule>();
  record(owner: ExecutionTarget, rules: readonly LinkedRule[]) {
    if (!this.owner || !sameBinding(this.owner, owner)) this.rules.clear();
    this.owner = owner;
    for (const rule of rules) {
      this.rules.delete(rule.id);
      this.rules.set(rule.id, rule);
    }
    for (const oldest of this.rules.keys()) {
      if (this.rules.size <= ruleLimit) break;
      this.rules.delete(oldest);
    }
  }
  followed(ids: readonly string[]) {
    for (const id of ids) {
      const rule = this.rules.get(id);
      if (rule)
        this.rules.set(id, { ...rule, chat: { ...rule.chat, followsChat: true, overridesChat: false } });
    }
  }
  linked(address: Address): LinkedAutomations | undefined {
    const owner = this.owner;
    if (!owner) return undefined;
    const key = addressKey(address);
    const rules = [...this.rules.values()].filter((rule) => addressKey(rule.address) === key);
    const [first] = rules;
    if (!first) return undefined;
    const pinned = pinnedTo(rules, first.chat);
    const following = rules.filter((rule) => rule.chat.followsChat).length;
    return {
      owner,
      gatewayHost: first.chat.gatewayHost,
      following,
      pinned,
      summary: summary(following, pinned.length),
    };
  }
}
