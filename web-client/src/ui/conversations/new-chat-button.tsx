import { Folder, House, SquarePen } from "lucide-react";
import { Menu, MenuItem } from "../design-system/menu";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

export function NewChatButton({
  onStart,
  chooseFolder,
  className,
}: {
  onStart(): void;
  chooseFolder(): void;
  className?: string;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const { hosts, selectedHostId, favoriteFolders } = useSnapshot();
  const start = () => {
    workspace.newConversation();
    onStart();
  };
  return (
    <Menu
      label="New chat (hold to choose a folder or host)"
      icon={<SquarePen size={19} />}
      className={className}
      primaryAction={start}
    >
      <MenuItem
        icon={<Folder size={16} />}
        disabled={!selectedHostId}
        onSelect={() => {
          onStart();
          chooseFolder();
        }}
      >
        Choose Folder…
      </MenuItem>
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
      {favoriteFolders.length > 0 && <hr />}
      {favoriteFolders.map((folder) => (
        <MenuItem
          key={folder.id}
          icon={<Folder size={16} />}
          onSelect={() => {
            run(() => workspace.selectFavoriteFolder(folder));
            onStart();
          }}
        >
          {folder.showsHostLabel ? `${folder.title} · ${folder.hostName}` : folder.title}
        </MenuItem>
      ))}
      {hosts.length > 1 && (
        <>
          <hr />
          {hosts.map((state) => (
            <MenuItem
              key={state.host.id}
              onSelect={() => {
                workspace.selectHost(state.host.id);
                onStart();
              }}
            >
              New Chat on {state.host.name}
            </MenuItem>
          ))}
        </>
      )}
    </Menu>
  );
}
