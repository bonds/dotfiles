// OMP-style composer predictions for OpenCode Desktop: ghost text in the
// empty composer after a clean turn, Tab or Right inserts it without sending.
// The prediction itself comes from the `composer-prediction` server plugin,
// which runs an ephemeral `session.generate` over the session's own cached
// prefix on the active model.

import plugin from "@opencode/plugin";

const RPC_ID = "composer-prediction";

export default plugin.defineWindow((ctx) => {
  const Composer = ctx.GetService("Composer");
  const Dialog = ctx.GetService("Dialog");
  const Server = ctx.GetService("Server");
  const Sessions = ctx.GetService("Sessions");

  const keyOf = (session) => `${session?.serverId ?? ""}\n${session?.id ?? ""}`;
  const routed = () => Sessions.Routed() ?? null;

  let activeGhost = null;
  let requestSeq = 0;

  const currentKey = () => {
    const session = routed();
    return session ? keyOf(session) : null;
  };

  const clearGhost = (force = false) => {
    if (!force && activeGhost === null) return;
    activeGhost = null;
    Composer.ClearGhostText();
  };

  const cancel = () => {
    requestSeq += 1;
    clearGhost(true);
  };

  const canShow = () => {
    if (!Server.IsLive()) return false;
    if (!Composer.Active() || Composer.Composing()) return false;
    if (Dialog.AnyOpen() || Composer.Picker() != null) return false;
    if (!Composer.IsEmpty() || Composer.Text().length > 0) return false;
    return true;
  };

  const showGhost = (sessionKey, text) => {
    if (activeGhost && activeGhost.sessionKey === sessionKey && activeGhost.text === text) return;
    activeGhost = { sessionKey, text };
    Composer.SetGhostText(text, { kind: "suggestion" });
  };

  async function predict(session, serverId) {
    const sessionKey = keyOf(session);
    const seq = ++requestSeq;
    clearGhost(true);
    if (!canShow()) return;
    try {
      const res = await Server.RpcAsync(
        RPC_ID,
        "predict",
        { sessionID: session.id },
        { server: serverId || session.serverId, directory: session.directory, timeout: 20 },
      );
      if (seq !== requestSeq || !res?.ok) return;
      const output = res.json && typeof res.json === "object" ? res.json.output : undefined;
      const text = typeof output?.text === "string" ? output.text.trim() : "";
      if (!text) return;
      const now = routed();
      if (!now || keyOf(now) !== sessionKey) return;
      if (!canShow()) return;
      showGhost(sessionKey, text);
    } catch {
      // A failed prediction just means no ghost text.
    }
  }

  // Trigger after a clean turn on the routed session, like OMP's agent_end.
  Server.OnEvent("session.execution.succeeded", { allServers: true }).Connect((event) => {
    if (event.type !== "session.execution.succeeded") return;
    const sessionID = event.data?.sessionID;
    if (!sessionID) return;
    const serverId = event.serverId || event.server || "";
    const session = routed();
    if (!session || session.id !== sessionID) return;
    if (serverId && session.serverId && serverId !== session.serverId) return;
    void predict(session, serverId || session.serverId);
  });

  // A new prompt, run, revert, delete or move makes any prediction stale.
  for (const type of [
    "session.execution.started",
    "session.inbox.enqueued",
    "session.revert.staged",
    "session.revert.committed",
    "session.deleted",
    "session.moved",
  ]) {
    Server.OnEvent(type, { allServers: true }).Connect((event) => {
      if (event.type !== type) return;
      const sessionID = event.data?.sessionID;
      if (!sessionID) return;
      const session = routed();
      if (!session || session.id !== sessionID) return;
      const serverId = event.serverId || event.server || "";
      if (serverId && session.serverId && serverId !== session.serverId) return;
      cancel();
    });
  }

  Composer.TextChanged.Connect((text) => {
    if (text.length > 0) cancel();
    else clearGhost();
  });

  Composer.Submitted.Connect(() => {
    cancel();
  });

  Composer.PickerChanged.Connect((picker) => {
    if (picker != null) clearGhost(true);
  });

  Sessions.RoutedChanged.Connect(() => {
    cancel();
  });

  const accept = () => {
    if (!activeGhost) return false;
    if (!Composer.Active() || !Composer.Focused() || Composer.Composing()) return false;
    if (Dialog.AnyOpen() || Composer.Picker() != null) return false;
    if (!Composer.IsEmpty() || Composer.Text().length > 0) return false;
    if (activeGhost.sessionKey !== currentKey()) return false;
    const text = activeGhost.text;
    activeGhost = null;
    Composer.ClearGhostText();
    Composer.SetText(text);
    Composer.Focus();
    Composer.SetSelection(text.length, text.length);
    Composer.RevealCaret();
    return true;
  };

  const dismiss = () => {
    if (!activeGhost) return false;
    if (!Composer.Active() || !Composer.Focused()) return false;
    if (activeGhost.sessionKey !== currentKey()) return false;
    clearGhost(true);
    return true;
  };

  ctx.AddCommand({
    id: "accept",
    title: "Accept prediction",
    bind: "tab",
    editable: true,
    hidden: true,
    run: accept,
  });

  ctx.AddCommand({
    id: "accept-right",
    title: "Accept prediction",
    bind: "right",
    editable: true,
    hidden: true,
    run: accept,
  });

  ctx.AddCommand({
    id: "dismiss",
    title: "Dismiss prediction",
    bind: "escape",
    editable: true,
    hidden: true,
    run: dismiss,
  });
});
