import "@ui-sdk/core/web.css";
import { createSignal, For, onCleanup, Show } from "solid-js";
import { render } from "@solidjs/web";
import { defaults, emptySnapshot, enqueueMedia, inspectMedia, loadLibrary, playMedia, queueCommand, queueState, resolveMedia, sourceNames,
  type Browser, type Capabilities, type Item, type Library, type MediaRecord, type OutputKind, type Playlist, type Preview, type Profile, type Scope, type Snapshot } from "./media";
import { LibraryView, Player, type Playing } from "./library";
import { ProfileEditor } from "./quality";
import { Downloads, Sidebar } from "./downloads";
import "./style.css";

const mediaKinds = { video: ["video", "audio"], track: ["audio"], photo: ["image"] } as const;
const browserNames = { chrome: "Chrome", edge: "Microsoft Edge", firefox: "Firefox" } as const;
const detailsText = (error: unknown) => error instanceof Error ? error.message : "The desktop engine could not complete the request.";

function duration(seconds: number | null) {
  if (seconds === null) return "";
  const value = Math.floor(seconds);
  return `${Math.floor(value / 60)}:${String(value % 60).padStart(2, "0")}`;
}

function Thumbnail(props: { item: Item }) {
  const [failed, setFailed] = createSignal(false);
  return <span class={`thumbnail ${props.item.kind}`}>
    <Show when={props.item.thumbnail && !failed()} fallback={<span aria-hidden="true">{props.item.kind === "photo" ? "▧" : "▷"}</span>}>
      <img src={props.item.thumbnail ?? ""} alt="" loading="lazy" referrerpolicy="no-referrer" onError={() => setFailed(true)} />
    </Show>
  </span>;
}

function App() {
  const [section, setSection] = createSignal<"new" | "downloads" | "library">("new");
  const [scope, setScope] = createSignal<Scope>("all");
  const [snapshot, setSnapshot] = createSignal<Snapshot>(emptySnapshot);
  const [library, setLibrary] = createSignal<Library>({ records: [], playlists: [] });
  const [destination, setDestination] = createSignal("");
  const [playing, setPlaying] = createSignal<Playing>();
  const [url, setUrl] = createSignal("");
  const [browser, setBrowser] = createSignal<Browser>("");
  const [preview, setPreview] = createSignal<Preview>();
  const [selected, setSelected] = createSignal<Set<string>>(new Set());
  const [profile, setProfile] = createSignal<Profile>(defaults("video"));
  const [overrides, setOverrides] = createSignal<Record<string, Profile>>({});
  const [editingKey, setEditingKey] = createSignal<string>();
  const [capabilities, setCapabilities] = createSignal<Record<string, Capabilities>>({});
  const [busy, setBusy] = createSignal(false);
  const [reading, setReading] = createSignal(false);
  const [error, setError] = createSignal("");
  const [status, setStatus] = createSignal("");
  let input!: HTMLInputElement;
  let pollInFlight = false;

  async function updateLibrary() {
    const result = await loadLibrary();
    setLibrary(result.library);
    setDestination(result.destination ?? "");
  }

  function applySnapshot(next: Snapshot | undefined) {
    if (!next || next.revision < snapshot().revision) return;
    const revised = next.revision !== snapshot().revision;
    setSnapshot(next);
    if (revised) void updateLibrary().catch(() => undefined);
  }

  if (window.__electrobunSendToHost) {
    void updateLibrary().catch(failure => setError(detailsText(failure)));
    const tick = async () => {
      if (pollInFlight) return;
      pollInFlight = true;
      try { applySnapshot(await queueState()); }
      catch (failure) { setError(detailsText(failure)); }
      finally { pollInFlight = false; }
    };
    void tick();
    const timer = window.setInterval(() => void tick(), 900);
    onCleanup(() => window.clearInterval(timer));
  }

  const defaultKind = (result: Preview): OutputKind => result.items.every(item => item.kind === "photo") ? "image" :
    result.platform === "spotify" || result.platform === "youtube_music" ? "audio" : "video";
  const availableKinds = (result: Preview): readonly OutputKind[] => result.items.every(item => item.kind === "photo") ? ["image"] :
    result.platform === "spotify" ? ["audio"] : ["video", "audio"];

  function navigate(next: "new" | "library") {
    setSection(next);
    setError("");
    setStatus("");
    if (next === "new") queueMicrotask(() => input?.focus());
    if (next === "library" && window.__electrobunSendToHost) void updateLibrary().catch(failure => setError(detailsText(failure)));
  }

  function open(scope: Scope) {
    setScope(scope);
    setSection("downloads");
    setError("");
  }

  async function command(...args: Parameters<typeof queueCommand>) {
    setError("");
    try { applySnapshot(await queueCommand(...args)); }
    catch (failure) { setError(detailsText(failure)); }
  }

  async function inspect(event: SubmitEvent) {
    event.preventDefault();
    if (busy() || !url().trim()) return;
    setBusy(true);
    setError("");
    setStatus("Resolving link…");
    setPreview(undefined);
    setOverrides({});
    setEditingKey(undefined);
    setCapabilities({});
    try {
      const result = await resolveMedia(url().trim(), browser());
      const saved = snapshot().default_profile;
      setProfile(saved && availableKinds(result).includes(saved.kind) ? saved : defaults(defaultKind(result)));
      setPreview(result);
      setSelected(new Set(result.items.map(item => item.key)));
    } catch (failure) { setError(detailsText(failure)); }
    finally { setBusy(false); setStatus(""); }
  }

  async function loadStreams(result: Preview, item: Item) {
    setReading(true);
    setError("");
    try {
      const resultStreams = await inspectMedia(result.source, item.key, browser());
      if (preview() === result) setCapabilities(previous => ({ ...previous, [item.key]: resultStreams }));
    } catch (failure) { setError(detailsText(failure)); }
    finally { setReading(false); }
  }

  function toggle(key: string, checked: boolean) {
    setSelected(previous => {
      const next = new Set(previous);
      if (checked) next.add(key);
      else next.delete(key);
      return next;
    });
  }

  async function add(result: Preview) {
    if (busy() || !selected().size) return;
    setBusy(true);
    setStatus("");
    setError("");
    try {
      const reply = await enqueueMedia({
        url: result.source, browser: browser(), profile: profile(),
        selection: [...selected()].map(key => ({ key, profile: overrides()[key] })),
      });
      applySnapshot(reply.snapshot);
      setStatus(reply.added ? `${reply.added} ${reply.added === 1 ? "download" : "downloads"} queued.` : "The selected downloads are already queued.");
      if (reply.added) setSelected(new Set<string>());
    } catch (failure) { setError(detailsText(failure)); }
    finally { setBusy(false); }
  }

  async function sync(url: string, settings: Profile | null, legacy?: Playlist["format"]) {
    if (busy()) return;
    setBusy(true);
    setError("");
    setStatus("Refreshing playlist…");
    try {
      const reply = await enqueueMedia({ url, browser: browser(), profile: settings ?? undefined, format: legacy }, true);
      applySnapshot(reply.snapshot);
      open("all");
      setStatus(`${reply.added} playlist items queued. The M3U8 is written once the queue finishes the batch.`);
    } catch (failure) { setStatus(""); setError(detailsText(failure)); }
    finally { setBusy(false); }
  }

  async function play(record: MediaRecord) {
    setError("");
    try { setPlaying({ record, media: await playMedia(record) }); }
    catch (failure) { setError(detailsText(failure)); }
  }

  function adjacent(file: MediaRecord, step: number) {
    const audio = library().records.filter(record => record.profile?.kind === "audio" || record.format !== "video");
    const index = audio.findIndex(record => record.file === file.file);
    return index === -1 ? undefined : audio[index + step];
  }

  return <div class="app transfer-app">
    <div class="workspace-shell">
      <Sidebar section={section()} scope={scope()} snapshot={snapshot()} navigate={navigate} open={open} />
      <main class="workspace">
        <Show when={status()}><p class="notice workspace-notice" role="status">{status()}</p></Show>
        <Show when={error()}><p class="notice error workspace-notice" role="alert">{error()}</p></Show>
        <Show when={section() === "downloads"}><Downloads snapshot={snapshot()} scope={scope()} command={command} play={play} /></Show>
        <Show when={section() === "library"}><LibraryView library={library()} busy={busy()} play={play} sync={playlist => void sync(playlist.url, playlist.profile, playlist.format)} /></Show>
        <Show when={section() === "new"}>
          <header class="heading"><h1>New download</h1></header>
          <section class="intake" aria-label="Link preview">
            <form onSubmit={inspect}>
              <label for="link">Media link</label>
              <div class="input-row">
                <input id="link" ref={input} type="url" required maxlength={4096} autocomplete="off" placeholder="https://…"
                  value={url()} disabled={busy()} onInput={event => setUrl(event.currentTarget.value)} />
                <button class="primary" type="submit" disabled={busy() || !url().trim()}>Preview link</button>
              </div>
            </form>
            <div class="source-bar">
              <ul class="sources" aria-label="Supported sources">
                <For each={Object.entries(sourceNames)}>{([key, name]) => <li class={preview()?.platform === key ? "source-active" : ""}>{name}</li>}</For>
              </ul>
              <details class="session-options">
                <summary>Browser session</summary>
                <div class="session-panel"><label for="browser-session">Use cookies from</label>
                  <select id="browser-session" value={browser()} disabled={busy()} onChange={event => {
                    setBrowser(event.currentTarget.value as Browser); setCapabilities({});
                  }}>
                    <option value="">No browser session</option>
                    <For each={Object.entries(browserNames)}>{([id, name]) => <option value={id}>{name}</option>}</For>
                  </select>
                </div>
              </details>
            </div>
          </section>
          <Show when={preview()} fallback={<section class="results empty empty-preview">
            <span class="empty-icon" aria-hidden="true"><i /></span><h2>Preview media</h2><p>Paste a link to see its items and source formats.</p>
          </section>}>
            {value => {
              const item = () => value().items.find(item => item.key === editingKey()) ?? (!value().collection ? value().items[0] : undefined);
              const customizing = () => !!editingKey();
              const selectedCount = () => value().items.filter(item => selected().has(item.key)).length;
              const settings = () => {
                const active = item();
                if (!active || !customizing()) return profile();
                return overrides()[active.key] ?? ((mediaKinds[active.kind] as readonly OutputKind[]).includes(profile().kind) ? profile() : defaults(mediaKinds[active.kind][0]));
              };
              return <div class="work-grid preview-grid">
                <section class="results" aria-label="Preview items">
                  <header class="result-header">
                    <div><h2>{value().title}</h2><span class="source-label">{sourceNames[value().platform]} · {value().items.length} {value().items.length === 1 ? "item" : "items"}</span></div>
                    <Show when={value().items.length > 1}><button class="quiet" type="button" disabled={busy()} onClick={() =>
                      setSelected(selectedCount() === value().items.length ? new Set<string>() : new Set(value().items.map(item => item.key)))}>
                      {selectedCount() === value().items.length ? "Deselect all" : "Select all"}
                    </button></Show>
                  </header>
                  <ul class="items"><For each={value().items}>{row => <li class={editingKey() === row.key ? "editing-item" : ""}>
                    <div class="preview-row">
                      <label class="item"><input type="checkbox" checked={selected().has(row.key)} disabled={busy()} onChange={event => toggle(row.key, event.currentTarget.checked)} />
                        <Thumbnail item={row} /><span class="item-info"><strong>{row.title}</strong><small>{row.byline || row.kind}</small></span>
                        <span class="item-time">{duration(row.duration)}</span></label>
                      <Show when={value().collection}><button type="button" class="quiet customize" aria-label={`Format settings for ${row.title}`}
                        onClick={() => setEditingKey(row.key)}>{overrides()[row.key] ? "Custom" : "Format"}</button></Show>
                    </div>
                  </li>}</For></ul>
                </section>
                <aside class="output export-panel">
                  <h2>{customizing() ? "Item output" : "Save selected"}</h2>
                  <p class="selection-count">{customizing() ? item()?.title : `${selectedCount()} selected`}</p>
                  <Show when={customizing()}>
                    <div class="job-actions">
                      <button class="quiet" type="button" onClick={() => setEditingKey(undefined)}>Batch output</button>
                      <button class="quiet" type="button" onClick={() => {
                        const key = editingKey()!;
                        setOverrides(previous => { const next = { ...previous }; delete next[key]; return next; });
                        setEditingKey(undefined);
                      }}>Use batch output</button>
                    </div>
                  </Show>
                  <ProfileEditor profile={settings()} kinds={item() ? mediaKinds[item()!.kind] : availableKinds(value())}
                    set={next => {
                      const active = item();
                      if (active && customizing()) setOverrides(previous => ({ ...previous, [active.key]: next }));
                      else setProfile(next);
                    }}
                    disabled={busy()} batch={!item()} embeddedAudio={value().platform === "instagram"} capabilities={item() ? capabilities()[item()!.key] : undefined} loading={reading()}
                    load={item() && !item()!.gallery ? () => void loadStreams(value(), item()!) : undefined} />
                  <div class="save-to">Save to<p class="path">{destination() || "Downloads / Local Media Manager"}</p></div>
                  <div class="result-actions">
                    <button class="primary download" type="button" disabled={busy() || !selected().size} onClick={() => void add(value())}>Queue {selectedCount()} {selectedCount() === 1 ? "item" : "items"}</button>
                    <Show when={value().collection && value().platform !== "instagram"}>
                      <button class="quiet" type="button" disabled={busy()} onClick={() => void sync(value().source, profile())}>Sync full list</button>
                    </Show>
                    <button class="quiet" type="button" disabled={busy()} onClick={() => void command("queue_profile", { profile: profile() })}>Set default output</button>
                  </div>
                </aside>
              </div>;
            }}
          </Show>
        </Show>
      </main>
    </div>
    <Show when={playing()} keyed>{current => <Player playing={current} close={() => setPlaying(undefined)}
      previous={adjacent(current.record, -1)} next={adjacent(current.record, 1)} busy={false} play={play} />}</Show>
  </div>;
}

render(() => <App />, document.getElementById("app")!);
