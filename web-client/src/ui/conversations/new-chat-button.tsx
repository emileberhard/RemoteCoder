import { House, SquarePen } from "lucide-react";
import { Menu, MenuChoice, MenuItem } from "../design-system/menu";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

export function NewChatButton({ onStart, className }: { onStart(): void; className?: string }) {
  const workspace = useWorkspace();
  const run = useRun();
  const { hosts, selectedHostId } = useSnapshot();
  const start = () => {
    workspace.newConversation();
    onStart();
  };
  return (
    <Menu
      label={
        hosts.length < 2 ? "New chat (hold to start in the home folder)" : "New chat (hold to choose a host)"
      }
      icon={<SquarePen size={19} />}
      className={className}
      primaryAction={start}
    >
      {hosts.length > 1 && (
        <>
          {hosts.map((state) => (
            <MenuChoice
              key={state.host.id}
              selected={state.host.id === selectedHostId}
              onSelect={() => {
                workspace.selectHost(state.host.id);
                onStart();
              }}
            >
              {state.host.name}
            </MenuChoice>
          ))}
          <hr />
        </>
      )}
      <MenuItem
        icon={<House size={16} />}
        disabled={!selectedHostId}
        onSelect={() => {
          run(() => workspace.newConversationInHome());
          onStart();
        }}
      >
        New Chat in Home Folder
      </MenuItem>
    </Menu>
  );
}
