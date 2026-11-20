// What the websocket clients share about the API they talk to.
//
// Sockets connect on /ws: builds after 6.6.0-alpha.10 take upgrades there only, and alpha.10 takes
// them on any path.
export const WS_PATH = "/ws";

/**
 * The id of the folder a websocket message says was created, or null for any other message.
 * 6.6.0-alpha.10 sends `aco.folder.created`; later builds send `record.changed` with
 * `type: "aco.folder"` and `change: "created"`.
 */
export const createdFolderId = message => {
    const id = message?.data?.id;
    if (!id) {
        return null;
    }
    if (message.action === "aco.folder.created") {
        return id;
    }
    if (
        message.action === "record.changed" &&
        message.data.type === "aco.folder" &&
        message.data.change === "created"
    ) {
        return id;
    }
    return null;
};
