import "@ui-sdk/core/web.css";
import Cancel01Icon from "@hugeicons/core-free-icons/Cancel01Icon";
import FilterHorizontalIcon from "@hugeicons/core-free-icons/FilterHorizontalIcon";
import Image01Icon from "@hugeicons/core-free-icons/Image01Icon";
import Link01Icon from "@hugeicons/core-free-icons/Link01Icon";
import MusicNote01Icon from "@hugeicons/core-free-icons/MusicNote01Icon";
import Tick01Icon from "@hugeicons/core-free-icons/Tick01Icon";
import Video01Icon from "@hugeicons/core-free-icons/Video01Icon";
import { createMemo, createSignal, For, onCleanup, Show } from "solid-js";
import { render } from "@solidjs/web";
import { Icon } from "./icon";
import { emptySnapshot, enqueueMedia, inspectMedia, loadLibrary, playMedia, queueCommand, queueState, resolveMedia, sourceNames,
  type Browser, type Capabilities, type Item, type Library, type MediaRecord, type OutputKind, type Playlist, type Preview, type Profile, type Snapshot } from "./media";
import { isAudioRecord, LibraryView, Player, type Playing } from "./library";
import { DownloadOptions, downloadProfile } from "./quality";
import { Downloads, Sidebar } from "./downloads";
import "./style.css";

const mediaKinds = { video: ["video", "audio"], track: ["audio"], photo: ["image"] } as const;
const thumbnailIcons = { video: Video01Icon, track: MusicNote01Icon, photo: Image01Icon };
const browserNames = { chrome: "Chrome", edge: "Microsoft Edge", firefox: "Firefox" } as const;
const detailsText = (error: unknown) => error instanceof Error ? error.message : "The desktop engine could not complete the request.";

function sameProfile(left: Profile, right: Profile) {
  return (Object.keys(left) as (keyof Profile)[]).every(field => left[field] === right[field]);
}

function mediaLink(value: string) {
  const candidate = value.trim();
  if (/^(?:(?:www\.|m\.|music\.)?youtube\.com|youtu\.be|open\.spotify\.com|(?:www\.)?instagram\.com)\//i.test(candidate)) {
    return `https://${candidate}`;
  }
  return candidate.replace(/^http:\/\//i, "https://");
}

function duration(seconds: number | null) {
  if (seconds === null) return "";
  const value = Math.floor(seconds);
  return `${Math.floor(value / 60)}:${String(value % 60).padStart(2, "0")}`;
}

function Thumbnail(props: { item: Item }) {
  const [failed, setFailed] = createSignal(false);
  return <span class={`thumbnail ${props.item.kind}`}>
    <Show when={props.item.thumbnail && !failed()} fallback={<Icon icon={thumbnailIcons[props.item.kind]} />}>
      <img src={props.item.thumbnail ?? ""} alt="" loading="lazy" referrerpolicy="no-referrer" onError={() => setFailed(true)} />
    </Show>
  </span>;
}

function flyToDownloads(count: number, from: HTMLButtonElement, to: HTMLSpanElement) {
  if (!from.isConnected || !to.isConnected) return;
  const start = from.getBoundingClientRect();
  const end = to.getBoundingClientRect();
  const x = start.left + start.width / 2;
  const y = start.top + start.height / 2;
  const endX = end.left + end.width / 2;
  const endY = end.top + end.height / 2;
  if (endY < 0 || endY > innerHeight || endX < 0 || endX > innerWidth) return;

  const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  const highlight = () => to.animate(
    [{ backgroundColor: "#f5c66b", color: "#18160e" }, { backgroundColor: "transparent" }],
    { duration: reduced ? 450 : 280, easing: "ease-out" },
  );
  if (reduced || y < 0 || y > innerHeight) {
    highlight();
    return;
  }

  const chip = document.createElement("span");
  chip.className = "queue-flight";
  chip.textContent = String(count);
  chip.setAttribute("aria-hidden", "true");
  chip.style.left = `${x}px`;
  chip.style.top = `${y}px`;
  document.body.append(chip);
  const dx = endX - x;
  const dy = endY - y;
  const arc = Math.min(80, y / 2, Math.abs(dx) * .16 + 22);
  const flight = chip.animate([
    { transform: "scale(.75)", opacity: 0, offset: 0 },
    { transform: `translate(${dx * .06}px, ${dy * .06 - arc * .3}px) scale(1.08)`, opacity: 1, offset: .19 },
    { transform: `translate(${dx * .55}px, ${dy * .55 - arc}px) scale(1)`, opacity: 1, offset: .58 },
    { transform: `translate(${dx}px, ${dy}px) scale(.68)`, opacity: .85, offset: 1 },
  ], { duration: 520, easing: "cubic-bezier(.25, .1, .24, 1)" });
  void flight.finished.then(() => {
    chip.remove();
    if (to.isConnected) highlight();
  }, () => chip.remove());
}

function App() {
  const [section, setSection] = createSignal<"new" | "downloads" | "library">("new");
  const [snapshot, setSnapshot] = createSignal<Snapshot>(emptySnapshot);
  const [library, setLibrary] = createSignal<Library>({ records: [], playlists: [] });
  const [playing, setPlaying] = createSignal<Playing>();
  const [url, setUrl] = createSignal("");
  const [browser, setBrowser] = createSignal<Browser>("");
  const [preview, setPreview] = createSignal<Preview>();
  const [selected, setSelected] = createSignal<Set<string>>(new Set());
  const [profile, setProfile] = createSignal<Profile>(downloadProfile("video"));
  const [overrides, setOverrides] = createSignal<Record<string, Profile>>({});
  const [editingKey, setEditingKey] = createSignal<string>();
  const [capabilities, setCapabilities] = createSignal<Record<string, Capabilities>>({});
  const [busy, setBusy] = createSignal(false);
  const [loadingPreview, setLoadingPreview] = createSignal(false);
  const [reading, setReading] = createSignal<Set<string>>(new Set());
  const [error, setError] = createSignal("");
  const [status, setStatus] = createSignal("");
  const [queueAnnouncement, setQueueAnnouncement] = createSignal("");
  let input!: HTMLInputElement;
  let downloadCount!: HTMLSpanElement;
  let pollInFlight = false;
  let libraryUpdating = false;
  let libraryDirty = false;
  let previewTimer: number | undefined;
  let requestVersion = 0;
  let requestedLink = "";
  onCleanup(() => window.clearTimeout(previewTimer));

  async function updateLibrary() {
    libraryDirty = true;
    if (libraryUpdating) return;
    libraryUpdating = true;
    try {
      while (libraryDirty) {
        libraryDirty = false;
        try { setLibrary((await loadLibrary()).library); }
        catch (failure) { if (section() === "library") setError(detailsText(failure)); }
      }
    } finally { libraryUpdating = false; }
  }

  const updateVisibleLibrary = () => { if (section() === "library" || playing()) void updateLibrary(); };

  function applySnapshot(next: Snapshot | undefined) {
    if (!next || next.revision < snapshot().revision) return;
    const revised = next.revision !== snapshot().revision;
    setSnapshot(next);
    if (revised) updateVisibleLibrary();
  }

  if (window.__electrobunSendToHost) {
    window.receiveLibraryChange = updateVisibleLibrary;
    window.addEventListener("focus", updateVisibleLibrary);
    const libraryTimer = window.setInterval(updateVisibleLibrary, 15_000);
    onCleanup(() => {
      delete window.receiveLibraryChange;
      window.removeEventListener("focus", updateVisibleLibrary);
      window.clearInterval(libraryTimer);
    });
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

  function navigate(next: "new" | "downloads" | "library") {
    setSection(next);
    setError("");
    setStatus("");
    if (next === "new") queueMicrotask(() => input?.focus());
    if (next === "library" && window.__electrobunSendToHost) void updateLibrary();
  }

  async function command(...args: Parameters<typeof queueCommand>) {
    setError("");
    try { applySnapshot(await queueCommand(...args)); }
    catch (failure) { setError(detailsText(failure)); }
  }

  function changeLink(value: string, immediate = false) {
    window.clearTimeout(previewTimer);
    const link = mediaLink(value);
    if (url() !== value || requestedLink !== link) {
      setUrl(value);
      setPreview(undefined);
      setLoadingPreview(false);
      setOverrides({});
      setEditingKey(undefined);
      setCapabilities({});
      setReading(new Set<string>());
      requestedLink = "";
      requestVersion++;
    }
    if (!link || link === requestedLink) return;
    setError("");
    setStatus("");
    if (immediate) void inspect(link);
    else if (/^https:\/\/[^/\s]+\/\S+/i.test(link)) {
      previewTimer = window.setTimeout(() => void inspect(link), 480);
    }
  }

  async function inspect(link: string) {
    const version = ++requestVersion;
    const session = browser();
    requestedLink = link;
    setLoadingPreview(true);
    try {
      const result = await resolveMedia(link, session);
      if (version !== requestVersion) return;
      setProfile(downloadProfile(defaultKind(result)));
      setPreview(result);
      setSelected(new Set(result.items.map(item => item.key)));
      const item = result.items[0];
      if (!result.collection && item?.kind === "video" && !item.gallery && !result.capabilities) void loadStreams(result, item);
    } catch (failure) {
      if (version === requestVersion) {
        requestedLink = "";
        setError(detailsText(failure));
      }
    } finally {
      if (version === requestVersion) setLoadingPreview(false);
    }
  }

  async function loadStreams(result: Preview, item: Item) {
    if (item.kind !== "video" || item.gallery || result.capabilities || capabilities()[item.key] || reading().has(item.key)) return;
    setReading(previous => new Set([...previous, item.key]));
    try {
      const resultStreams = await inspectMedia(result.source, item.key, browser());
      if (preview() === result) setCapabilities(previous => ({ ...previous, [item.key]: resultStreams }));
    } catch {
      // The automatic quality remains usable if the provider does not list its formats.
    } finally {
      if (preview() === result) setReading(previous => new Set([...previous].filter(key => key !== item.key)));
    }
  }

  function toggle(key: string, checked: boolean) {
    setSelected(previous => {
      const next = new Set(previous);
      if (checked) next.add(key);
      else next.delete(key);
      return next;
    });
  }

  async function add(result: Preview, items: Item[], button: HTMLButtonElement) {
    if (busy() || !items.length) return;
    setBusy(true);
    setStatus("");
    setQueueAnnouncement("");
    setError("");
    try {
      const reply = await enqueueMedia({
        url: result.source, browser: browser(), profile: profile(),
        selection: items.map(item => ({ key: item.key, profile: overrides()[item.key] })),
      });
      applySnapshot(reply.snapshot);
      if (reply.added) {
        setQueueAnnouncement(`${reply.added} ${reply.added === 1 ? "download" : "downloads"} queued.`);
        flyToDownloads(reply.added, button, downloadCount);
      } else {
        setStatus("The selected downloads are already queued.");
      }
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
      navigate("downloads");
      setStatus(`${reply.added} playlist items queued. The M3U8 is written once the queue finishes the batch.`);
    } catch (failure) { setStatus(""); setError(detailsText(failure)); }
    finally { setBusy(false); }
  }

  async function play(record: MediaRecord) {
    setError("");
    try {
      setPlaying({ record, media: await playMedia(record) });
      updateVisibleLibrary();
    }
    catch (failure) { setError(detailsText(failure)); }
  }

  function adjacent(file: MediaRecord, step: number) {
    const audio = library().records.filter(isAudioRecord);
    const index = audio.findIndex(record => record.file === file.file);
    return index === -1 ? undefined : audio[index + step];
  }

  return <div class="app transfer-app">
    <div class="workspace-shell">
      <Sidebar section={section()} snapshot={snapshot()} navigate={navigate} downloadCountRef={element => { downloadCount = element; }} />
      <main class="workspace">
        <span class="visually-hidden" role="status">{queueAnnouncement()}</span>
        <Show when={status()}><p class="notice workspace-notice" role="status">{status()}</p></Show>
        <Show when={error()}><p class="notice error workspace-notice" role="alert">{error()}</p></Show>
        <Show when={section() === "downloads"}><Downloads snapshot={snapshot()} command={command} play={play} /></Show>
        <Show when={section() === "library"}><LibraryView library={library()} busy={busy()} play={play} sync={playlist => void sync(playlist.url, playlist.profile, playlist.format)} /></Show>
        <Show when={section() === "new"}>
          <header class="heading intake-heading">
            <h1>New download</h1>
            <details class="session-options">
              <summary>Browser session</summary>
              <div class="session-panel">
                <label for="browser-session">Use cookies from</label>
                <select id="browser-session" value={browser()} disabled={busy()} onChange={event => {
                  setBrowser(event.currentTarget.value as Browser);
                  requestedLink = "";
                  changeLink(url(), true);
                }}>
                  <option value="">No browser session</option>
                  <For each={Object.entries(browserNames)}>{([id, name]) => <option value={id}>{name}</option>}</For>
                </select>
              </div>
            </details>
          </header>
          <form class="link-intake" aria-label="Media link" onSubmit={event => { event.preventDefault(); changeLink(url(), true); }}>
            <Icon icon={Link01Icon} />
            <input id="link" ref={input} type="text" inputmode="url" aria-label="Paste a media link" maxlength={4096} autofocus
              autocomplete="off" spellcheck={false} placeholder="Paste a media link" value={url()}
              onInput={event => changeLink(event.currentTarget.value)}
              onPaste={event => {
                const clipboard = event.clipboardData?.getData("text").trim();
                if (!clipboard) return;
                const link = clipboard.match(/https?:\/\/[^\s<>"]+/i)?.[0] ?? clipboard;
                event.preventDefault();
                changeLink(link.slice(0, 4096), true);
              }} />
            <Show when={loadingPreview()}><span class="link-spinner" role="status" aria-label="Loading preview" /></Show>
            <Show when={url()}><button class="icon-button" type="button" aria-label="Clear link" title="Clear link"
              onClick={() => { changeLink(""); input.focus(); }}><Icon icon={Cancel01Icon} /></button></Show>
          </form>
          <Show when={!url()}><p class="supported-sources">YouTube · YouTube Music · Spotify · Instagram</p></Show>
          <Show when={preview()} keyed>{value => {
            const one = () => !value.collection ? value.items[0] : undefined;
            const item = () => value.items.find(row => row.key === editingKey()) ?? one();
            const selectedItems = createMemo(() => value.items.filter(row => selected().has(row.key)));
            const selectedCount = () => selectedItems().length;
            const availableItems = createMemo(() => {
              const pending = new Map<string, Profile[]>();
              for (const job of snapshot().jobs) {
                if (job.state !== "queued" && job.state !== "running") continue;
                const profiles = pending.get(job.item.key) ?? [];
                profiles.push(job.settings);
                pending.set(job.item.key, profiles);
              }
              return selectedItems().filter(row => {
                const requested = overrides()[row.key] ?? profile();
                // Match the default output the scheduler applies to photos and music tracks.
                const settings = row.kind === "photo" && requested.kind !== "image" ? downloadProfile("image") :
                  row.kind === "track" && requested.kind !== "audio" ? downloadProfile("audio") : requested;
                return !pending.get(row.key)?.some(existing => sameProfile(settings, existing));
              });
            });
            const settings = () => {
              const active = item();
              if (!active || !editingKey()) return profile();
              return overrides()[active.key] ?? ((mediaKinds[active.kind] as readonly OutputKind[]).includes(profile().kind) ? profile() : downloadProfile(mediaKinds[active.kind][0]));
            };
            return <div class="work-grid preview-grid">
              <section class="results media-preview" aria-label="Media preview">
                <Show when={one()} fallback={<>
                  <header class="result-header">
                    <div><h2>{value.title}</h2><span class="source-label">{sourceNames[value.platform]} · {selectedCount()}/{value.items.length} selected</span></div>
                    <Show when={value.items.length > 1}><button class="quiet" type="button" disabled={busy()} onClick={() =>
                      setSelected(selectedCount() === value.items.length ? new Set<string>() : new Set(value.items.map(row => row.key)))}>
                      {selectedCount() === value.items.length ? "Deselect all" : "Select all"}
                    </button></Show>
                  </header>
                  <ul class="items"><For each={value.items}>{row => <li class={editingKey() === row.key ? "editing-item" : ""}>
                    <div class="preview-row">
                      <label class="item"><input type="checkbox" aria-label={row.title} checked={selected().has(row.key)} disabled={busy()} onChange={event => toggle(row.key, event.currentTarget.checked)} />
                        <Thumbnail item={row} /><span class="item-info"><strong>{row.title}</strong><small>{row.byline}</small></span>
                        <span class="item-time">{duration(row.duration)}</span></label>
                      <button type="button" class="icon-button customize" title="Item format" aria-label={`Format for ${row.title}`}
                        aria-pressed={editingKey() === row.key ? "true" : "false"} disabled={busy()} onClick={() => {
                          if (editingKey() === row.key) setEditingKey(undefined);
                          else { setEditingKey(row.key); void loadStreams(value, row); }
                        }}>
                        <Icon icon={FilterHorizontalIcon} />
                      </button>
                    </div>
                  </li>}</For></ul>
                </>}>{row => <div class="single-media">
                  <Thumbnail item={row()} />
                  <div>
                    <h2>{row().title}</h2>
                    <p>{[row().byline, sourceNames[value.platform], duration(row().duration)].filter(Boolean).join(" · ")}</p>
                  </div>
                </div>}</Show>
              </section>
              <aside class="output export-panel" aria-label="Download options">
                <Show when={editingKey()}>
                  <div class="item-edit-header">
                    <p title={item()?.title}>{item()?.title}</p>
                    <button class="icon-button" type="button" title="Done" aria-label="Close item format" onClick={() => setEditingKey(undefined)}><Icon icon={Tick01Icon} /></button>
                  </div>
                </Show>
                <DownloadOptions profile={settings()} kinds={item() ? mediaKinds[item()!.kind] : availableKinds(value)}
                  set={next => {
                    const active = item();
                    if (active && editingKey()) setOverrides(previous => ({ ...previous, [active.key]: next }));
                    else setProfile(next);
                  }}
                  disabled={busy()} capabilities={value.capabilities ?? (item() ? capabilities()[item()!.key] : undefined)}
                  loading={!!item() && reading().has(item()!.key)} />
                <Show when={editingKey() && item() && overrides()[item()!.key]}>
                  <button class="text-button" type="button" onClick={() => {
                    const key = editingKey()!;
                    setOverrides(previous => { const next = { ...previous }; delete next[key]; return next; });
                    setEditingKey(undefined);
                  }}>Use playlist settings</button>
                </Show>
                <div class="result-actions">
                  <button class="primary download" type="button" disabled={busy() || !availableItems().length}
                    onClick={event => void add(value, availableItems(), event.currentTarget)}>
                    {selectedCount() && !availableItems().length ? "In queue" : value.collection ? `Download selected (${availableItems().length})` : "Download"}
                  </button>
                  <Show when={value.collection && value.platform !== "instagram"}>
                    <button class="text-button" type="button" disabled={busy()} onClick={() => void sync(value.source, profile())}>Sync playlist</button>
                  </Show>
                </div>
              </aside>
            </div>;
          }}</Show>
        </Show>
      </main>
    </div>
    <Show when={playing()} keyed>{current => <Player playing={current} close={() => setPlaying(undefined)}
      previous={adjacent(current.record, -1)} next={adjacent(current.record, 1)} busy={false} play={play} />}</Show>
  </div>;
}

render(() => <App />, document.getElementById("app")!);
