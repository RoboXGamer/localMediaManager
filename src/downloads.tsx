import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/solid/collapsible";
import { createMemo, createSignal, For, Show } from "solid-js";
import { fileSize, inspectMedia, sourceNames, type Browser, type Capabilities, type Job, type Scope, type Snapshot } from "./media";
import { actualLabel, DownloadOptions, profileLabel } from "./quality";
import { type Profile } from "./media";

export const attention = (job: Job) => job.state === "failed" || job.state === "interrupted";
export const settled = (job: Job) => job.state === "completed" || job.state === "cancelled";
const stateNames = { queued: "Queued", running: "Running", completed: "Completed", cancelled: "Cancelled", failed: "Failed", interrupted: "Interrupted" } as const;
const stageNames = { waiting_for_download: "Waiting for transfer", resolving: "Resolving source", downloading: "Downloading", waiting_for_encoder: "Waiting for encoder", converting: "Converting", tagging: "Tagging" } as const;
type Command = Parameters<typeof import("./media").queueCommand>;

function elapsed(seconds: number) {
  const time = Math.ceil(seconds);
  return time >= 60 ? `${Math.floor(time / 60)}m ${time % 60}s` : `${time}s`;
}

export function Sidebar(props: {
  section: "new" | "downloads" | "library"; scope: Scope; snapshot: Snapshot;
  navigate: (section: "new" | "library") => void; open: (scope: Scope) => void;
}) {
  return <aside class="sidebar" aria-label="Media workspace">
    <div class="brand"><span class="brand-icon" aria-hidden="true"><i /></span><span>Local Media Manager</span></div>
    <button type="button" class="primary new-download" onClick={() => props.navigate("new")}>New download <span aria-hidden="true">＋</span></button>
    <nav aria-label="Main navigation" class="side-nav">
      <button type="button" class="side-row" aria-current={props.section === "downloads" && props.scope === "all" ? "page" : undefined} onClick={() => props.open("all")}>
        <span>Downloads</span><span class="side-count">{props.snapshot.jobs.filter(job => job.state === "queued" || job.state === "running").length}</span>
      </button>
      <button type="button" class="side-row" aria-current={props.section === "library" ? "page" : undefined} onClick={() => props.navigate("library")}>Local library</button>
    </nav>
    <nav aria-label="Download status" class="side-nav shelves">
      <button type="button" class="side-row" aria-current={props.section === "downloads" && props.scope === "attention" ? "page" : undefined} onClick={() => props.open("attention")}>
        <span>Needs attention</span><span class="side-count attention-count">{props.snapshot.jobs.filter(attention).length}</span>
      </button>
      <button type="button" class="side-row" aria-current={props.section === "downloads" && props.scope === "settled" ? "page" : undefined} onClick={() => props.open("settled")}>
        <span>Download history</span><span class="side-count">{props.snapshot.jobs.filter(settled).length}</span>
      </button>
    </nav>
  </aside>;
}

export function Downloads(props: {
  snapshot: Snapshot; scope: Scope; command: (...args: Command) => Promise<void>; play: (record: NonNullable<Job["record"]>) => void;
}) {
  const [query, setQuery] = createSignal("");
  const [active, setActive] = createSignal<number>();
  const [marked, setMarked] = createSignal<Set<number>>(new Set());
  const [limit, setLimit] = createSignal(25);
  const [editing, setEditing] = createSignal<Profile>();
  const [browser, setBrowser] = createSignal<Browser>("");
  const [streamData, setStreamData] = createSignal<Capabilities>();
  const [reading, setReading] = createSignal(false);
  const [historyToggle, setHistoryToggle] = createSignal(false);
  const historyOpen = () => historyToggle() || props.scope === "settled" || !!query().trim();
  const filtered = createMemo(() => props.snapshot.jobs.filter(job => {
    if (props.scope === "attention" && !attention(job)) return false;
    if (props.scope === "settled" && !settled(job)) return false;
    return `${job.item.title} ${job.item.byline ?? ""} ${sourceNames[job.platform]}`.toLowerCase().includes(query().trim().toLowerCase());
  }));
  const selected = () => filtered().find(job => job.id === active());
  const working = () => filtered().filter(job => job.state === "running" || job.state === "queued")
    .sort((a, b) => Number(b.state === "running") - Number(a.state === "running") || a.order - b.order);
  const history = () => filtered().filter(settled).sort((a, b) => b.id - a.id);
  const retryable = (job: Job) => attention(job) || job.state === "cancelled";
  const markedJobs = () => filtered().filter(job => marked().has(job.id));

  function mark(jobId: number, checked: boolean) {
    setMarked(previous => {
      const next = new Set(previous);
      if (checked) next.add(jobId);
      else next.delete(jobId);
      return next;
    });
  }

  async function bulk(action: "job_cancel" | "job_retry", matches: (job: Job) => boolean) {
    const ids = markedJobs().filter(matches).map(job => job.id);
    if (!ids.length) return;
    await props.command(action, { jobs: ids });
    setMarked(previous => new Set([...previous].filter(id => !ids.includes(id))));
  }

  function select(job: Job) {
    setActive(job.id);
    setEditing(undefined);
    setStreamData(undefined);
    setReading(false);
    setBrowser(job.browser ?? "");
  }

  async function read(job: Job) {
    if (job.item.gallery || job.item.kind !== "video") return;
    const session = browser();
    setReading(true);
    try {
      const output = await inspectMedia(job.source, job.item.key, session, job.id);
      if (active() === job.id && browser() === session) setStreamData(output);
    } catch {
      // Retrying remains available with the automatic quality.
    } finally {
      if (active() === job.id && browser() === session) setReading(false);
    }
  }

  function row(id: number) {
    const job = () => props.snapshot.jobs.find(value => value.id === id)!;
    const progress = () => job().progress;
    const percent = () => progress()?.total ? Math.min(100, 100 * progress()!.bytes / progress()!.total!) : undefined;
    return <li class="job-entry">
      <input type="checkbox" checked={marked().has(id)} aria-label={`Select ${job().item.title}`}
        onChange={event => mark(id, event.currentTarget.checked)} />
      <button type="button" class="job-row" aria-current={active() === id ? "true" : undefined} onClick={() => select(job())}>
      <div><strong>{job().item.title}</strong><small>{sourceNames[job().platform]} · {profileLabel(job().settings)}</small></div>
      <span class={`job-state ${job().state}`}>{progress() ? stageNames[progress()!.stage] : stateNames[job().state]}</span>
      <Show when={job().state === "running" && progress()?.stage === "downloading"}>
        <progress aria-label="Download progress" max={100} value={percent()} />
        <small class="job-metrics">{progress()?.bytes ? fileSize(progress()!.bytes) : ""}
          {progress()?.total ? ` / ${progress()!.estimated ? "≈ " : ""}${fileSize(progress()!.total!)}` : ""}
          {progress()?.speed ? ` · ${fileSize(progress()!.speed!)}/s` : ""}
          {progress()?.eta !== null && progress()?.eta !== undefined ? ` · ETA ${elapsed(progress()!.eta!)}` : ""}</small>
      </Show>
    </button></li>;
  }

  return <>
    <header class="heading"><h1>{props.scope === "attention" ? "Needs attention" : props.scope === "settled" ? "Download history" : "Downloads"}</h1></header>
    <div class="queue-toolbar">
      <label class="search-label">Search downloads<input type="search" placeholder="Title, creator, or source" value={query()} onInput={event => { setQuery(event.currentTarget.value); setLimit(25); }} /></label>
      <Show when={props.scope === "all"}>
        <button class="quiet" type="button" onClick={() => void props.command("queue_toggle", {})}>{props.snapshot.paused ? "Resume queue" : "Pause queue"}</button>
      </Show>
    </div>
    <Show when={markedJobs().length}>
      <div class="job-actions" aria-label="Selected downloads">
        <span class="source-label">{markedJobs().length} selected</span>
        <button class="quiet" type="button" disabled={!markedJobs().some(job => job.state === "queued" || job.state === "running")}
          onClick={() => void bulk("job_cancel", job => job.state === "queued" || job.state === "running")}>Cancel selected</button>
        <button class="quiet" type="button" disabled={!markedJobs().some(retryable)}
          onClick={() => void bulk("job_retry", retryable)}>Retry selected</button>
        <button class="quiet" type="button" onClick={() => setMarked(new Set<number>())}>Clear selection</button>
      </div>
    </Show>
    <div class="work-grid download-grid">
      <section class="results" aria-label="Download jobs">
        <Show when={props.scope !== "attention" && props.scope !== "settled"}>
          <header class="result-header"><h2>Running and queued</h2><span class="source-label">{working().length}</span></header>
          <ul class="job-list"><For each={working().map(job => job.id)} fallback={<li class="small-empty">No running or queued downloads</li>}>{row}</For></ul>
        </Show>
        <Show when={props.scope !== "settled" && (props.scope === "attention" || filtered().some(attention))}>
          <header class="result-header"><h2>Needs attention</h2><span class="source-label">{filtered().filter(attention).length}</span></header>
          <ul class="job-list"><For each={filtered().filter(attention).map(job => job.id)} fallback={<li class="small-empty">No downloads need attention</li>}>{row}</For></ul>
        </Show>
        <Show when={props.scope !== "attention" && (props.scope === "settled" || history().length)}>
          <Collapsible open={historyOpen()} onOpenChange={open => setHistoryToggle(open)}>
            <CollapsibleTrigger class="history-trigger">Settled <span>{history().length}</span></CollapsibleTrigger>
            <CollapsiblePanel>
              <ul class="job-list"><For each={history().slice(0, limit()).map(job => job.id)} fallback={<li class="small-empty">No settled downloads</li>}>{row}</For></ul>
              <Show when={history().length > limit()}><button type="button" class="quiet more-history" onClick={() => setLimit(limit() + 25)}>Show more history</button></Show>
            </CollapsiblePanel>
          </Collapsible>
          <Show when={!historyOpen() && selected() && settled(selected()!)}><button class="side-row" aria-current="true" type="button" onClick={() => select(selected()!)}>{selected()!.item.title}</button></Show>
        </Show>
      </section>
      <aside class="output job-detail" aria-label="Download details">
        <Show when={selected()} fallback={<><h2>Download details</h2><p class="field-hint">Select a download to see its source, output, and controls.</p></>}>
          {job => <>
            <h2>{job().item.title}</h2>
            <p class="selection-count">{stateNames[job().state]} · {sourceNames[job().platform]}</p>
            <dl class="job-specs">
              <dt>Requested output</dt><dd>{profileLabel(job().settings)}</dd>
              <Show when={job().settings.video_id || job().settings.audio_id}>
                <dt>Format IDs</dt><dd>{[job().settings.video_id, job().settings.audio_id].filter(Boolean).join(" + ")}</dd>
              </Show>
              <dt>Source file</dt><dd>{actualLabel(job().record?.source_info)}</dd>
              <dt>Saved output</dt><dd>{actualLabel(job().record?.actual)}</dd>
              <Show when={job().record}><dt>File path</dt><dd>{job().record!.file}</dd></Show>
              <Show when={job().batch !== null && props.snapshot.batches.find(batch => batch.id === job().batch)?.playlist}>
                <dt>M3U8 playlist</dt><dd>{props.snapshot.batches.find(batch => batch.id === job().batch)?.playlist?.file}</dd>
              </Show>
            </dl>
            <Show when={job().error_text}><p class="notice error">{job().error_text}</p></Show>
            <div class="job-actions">
              <Show when={job().record}><button class="primary" type="button" onClick={() => props.play(job().record!)}>{job().item.kind === "photo" ? "View file" : "Play file"}</button></Show>
              <Show when={job().state === "queued" || job().state === "running"}>
                <button class="quiet" type="button" onClick={() => void props.command("job_cancel", { job: job().id })}>Cancel download</button>
              </Show>
              <Show when={job().state === "queued"}>
                <button class="quiet" type="button" onClick={() => void props.command("job_reorder", { job: job().id, direction: -1 })}>Move up</button>
                <button class="quiet" type="button" onClick={() => void props.command("job_reorder", { job: job().id, direction: 1 })}>Move down</button>
              </Show>
              <Show when={retryable(job())}>
                <button class="primary" type="button" onClick={() => void props.command("job_retry", { job: job().id })}>Retry download</button>
                <button class="quiet" type="button" onClick={() => {
                  if (editing()) setEditing(undefined);
                  else { setEditing({ ...job().settings }); void read(job()); }
                }}>Change format</button>
              </Show>
            </div>
            <Show when={editing() && retryable(job())}>
              <label class="retry-browser">Browser session<select value={browser()} onChange={event => {
                setBrowser(event.currentTarget.value as Browser);
                setStreamData(undefined);
                void read(job());
              }}>
                <option value="">No browser session</option><option value="chrome">Chrome</option><option value="edge">Edge</option><option value="firefox">Firefox</option>
              </select></label>
              <DownloadOptions profile={editing()!} set={setEditing} kinds={job().item.kind === "photo" ? ["image"] : job().item.kind === "track" ? ["audio"] : ["video", "audio"]}
                capabilities={streamData()} loading={reading()} />
              <button class="primary" type="button" onClick={() => void props.command("job_retry", { job: job().id, profile: editing(), browser: browser() || null }).then(() => setEditing(undefined))}>Retry</button>
            </Show>
          </>}
        </Show>
      </aside>
    </div>
  </>;
}
