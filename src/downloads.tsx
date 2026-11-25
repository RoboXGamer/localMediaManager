import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/solid/collapsible";
import Add01Icon from "@hugeicons/core-free-icons/Add01Icon";
import ArrowDown01Icon from "@hugeicons/core-free-icons/ArrowDown01Icon";
import ArrowUp01Icon from "@hugeicons/core-free-icons/ArrowUp01Icon";
import Cancel01Icon from "@hugeicons/core-free-icons/Cancel01Icon";
import Download01Icon from "@hugeicons/core-free-icons/Download01Icon";
import Image01Icon from "@hugeicons/core-free-icons/Image01Icon";
import LibraryIcon from "@hugeicons/core-free-icons/LibraryIcon";
import { createMemo, createSignal, For, Show } from "solid-js";
import { Icon } from "./icon";
import { fileSize, inspectMedia, sourceNames, type Browser, type Capabilities, type Job, type Snapshot } from "./media";
import { DownloadOptions, profileLabel } from "./quality";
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
  section: "new" | "downloads" | "library"; snapshot: Snapshot;
  navigate: (section: "new" | "downloads" | "library") => void;
  downloadCountRef: (element: HTMLSpanElement) => void;
}) {
  return <aside class="sidebar" aria-label="Media workspace">
    <div class="brand"><Icon icon={Image01Icon} class="brand-icon" /><span>Local Media Manager</span></div>
    <button type="button" class="primary new-download" onClick={() => props.navigate("new")}>
      <Icon icon={Add01Icon} class="sidebar-icon" />
      New download
    </button>
    <nav aria-label="Main navigation" class="side-nav">
      <button type="button" class="side-row" aria-current={props.section === "downloads" ? "page" : undefined} onClick={() => props.navigate("downloads")}>
        <Icon icon={Download01Icon} class="sidebar-icon" />
        <span>Downloads</span><span class="side-count download-count" ref={props.downloadCountRef}>{props.snapshot.jobs.filter(job => job.state === "queued" || job.state === "running").length}</span>
      </button>
      <button type="button" class="side-row" aria-current={props.section === "library" ? "page" : undefined} onClick={() => props.navigate("library")}>
        <Icon icon={LibraryIcon} class="sidebar-icon" />
        Local library
      </button>
    </nav>
  </aside>;
}

export function Downloads(props: {
  snapshot: Snapshot; command: (...args: Command) => Promise<void>; play: (record: NonNullable<Job["record"]>) => void;
}) {
  const [query, setQuery] = createSignal("");
  const [marked, setMarked] = createSignal<Set<number>>(new Set());
  const [limit, setLimit] = createSignal(25);
  const [editing, setEditing] = createSignal<Profile>();
  const [editingJob, setEditingJob] = createSignal<number>();
  const [browser, setBrowser] = createSignal<Browser>("");
  const [streamData, setStreamData] = createSignal<Capabilities>();
  const [reading, setReading] = createSignal(false);
  const [historyToggle, setHistoryToggle] = createSignal(false);
  let streamRequest = 0;
  const historyOpen = () => historyToggle() || !!query().trim();
  const filtered = createMemo(() => props.snapshot.jobs.filter(job =>
    !job.history_removed && `${job.item.title} ${job.item.byline ?? ""} ${sourceNames[job.platform]}`.toLowerCase().includes(query().trim().toLowerCase()),
  ));
  const working = () => filtered().filter(job => job.state === "running" || job.state === "queued")
    .sort((a, b) => Number(b.state === "running") - Number(a.state === "running") || a.order - b.order);
  const history = () => filtered().filter(settled).sort((a, b) => b.id - a.id);
  const issues = () => filtered().filter(attention);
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

  function toggleFormat(job: Job) {
    if (editingJob() === job.id) {
      setEditingJob(undefined);
      return;
    }
    setEditingJob(job.id);
    setEditing({ ...job.settings });
    setStreamData(undefined);
    setReading(false);
    setBrowser(job.browser ?? "");
    void read(job);
  }

  async function read(job: Job) {
    if (job.item.gallery || job.item.kind !== "video") return;
    const request = ++streamRequest;
    setReading(true);
    try {
      const output = await inspectMedia(job.source, job.item.key, browser(), job.id);
      if (editingJob() === job.id && request === streamRequest) setStreamData(output);
    } catch {
      // Retrying remains available with the automatic quality.
    } finally {
      if (editingJob() === job.id && request === streamRequest) setReading(false);
    }
  }

  function row(id: number) {
    const job = () => props.snapshot.jobs.find(value => value.id === id)!;
    const progress = () => job().progress;
    const percent = () => progress()?.total ? Math.min(100, 100 * progress()!.bytes / progress()!.total!) : undefined;
    return <li class="job-entry">
      <input type="checkbox" checked={marked().has(id)} aria-label={`Select ${job().item.title}`}
        onChange={event => mark(id, event.currentTarget.checked)} />
      <div class="job-row">
        <div class="job-summary">
          <strong>{job().item.title}</strong>
          <small>{sourceNames[job().platform]} · {profileLabel(job().settings)}</small>
        </div>
        <div class="row-controls">
          <span class={`job-state ${job().state}`}>{progress() ? stageNames[progress()!.stage] : stateNames[job().state]}</span>
          <Show when={job().record}>
            {record => <button class="quiet" type="button" onClick={() => props.play(record())}>{job().item.kind === "photo" ? "View" : "Play"}</button>}
          </Show>
          <Show when={job().state === "queued"}>
            <button class="icon-button" type="button" aria-label="Move up" title="Move up"
              onClick={() => void props.command("job_reorder", { job: id, direction: -1 })}><Icon icon={ArrowUp01Icon} /></button>
            <button class="icon-button" type="button" aria-label="Move down" title="Move down"
              onClick={() => void props.command("job_reorder", { job: id, direction: 1 })}><Icon icon={ArrowDown01Icon} /></button>
          </Show>
          <Show when={job().state === "queued" || job().state === "running"}>
            <button class="quiet" type="button" onClick={() => void props.command("job_cancel", { job: id })}>Cancel</button>
          </Show>
          <Show when={retryable(job())}>
            <button class="quiet" type="button" onClick={() => void props.command("job_retry", { job: id })}>Retry</button>
            <button class="text-button" type="button" aria-expanded={editingJob() === id ? "true" : "false"} onClick={() => toggleFormat(job())}>Change format</button>
          </Show>
          <Show when={settled(job())}>
            <button class="icon-button" type="button" aria-label={`Remove ${job().item.title} from history`} title="Remove from history"
              onClick={() => void props.command("job_remove_history", { job: id })}><Icon icon={Cancel01Icon} /></button>
          </Show>
        </div>
        <Show when={job().state === "running" && progress()?.stage === "downloading"}>
          <progress aria-label="Download progress" max={100} value={percent()} />
          <small class="job-metrics">{progress()?.bytes ? fileSize(progress()!.bytes) : ""}
            {progress()?.total ? ` / ${progress()!.estimated ? "≈ " : ""}${fileSize(progress()!.total!)}` : ""}
            {progress()?.speed ? ` · ${fileSize(progress()!.speed!)}/s` : ""}
            {progress()?.eta !== null && progress()?.eta !== undefined ? ` · ETA ${elapsed(progress()!.eta!)}` : ""}</small>
        </Show>
        <Show when={job().state === "running" && progress()?.stage === "converting"}>
          <progress aria-label="Conversion progress" max={1} value={progress()?.fraction ?? undefined} />
          <Show when={progress()?.fraction != null}>
            <small class="job-metrics">{Math.round(progress()!.fraction! * 100)}%
              {progress()?.eta != null ? ` · ETA ${elapsed(progress()!.eta!)}` : ""}</small>
          </Show>
        </Show>
        <Show when={job().error_text}><p class="job-error">{job().error_text}</p></Show>
        <Show when={editingJob() === id && retryable(job()) && editing()}>
          {profile => <div class="job-retry">
            <label class="retry-browser">Browser session<select value={browser()} onChange={event => {
              setBrowser(event.currentTarget.value as Browser);
              setStreamData(undefined);
              void read(job());
            }}>
              <option value="">No browser session</option><option value="chrome">Chrome</option><option value="edge">Edge</option><option value="firefox">Firefox</option>
            </select></label>
            <DownloadOptions profile={profile()} set={setEditing} kinds={job().item.kind === "photo" ? ["image"] : job().item.kind === "track" ? ["audio"] : ["video", "audio"]}
              capabilities={streamData()} loading={reading()} />
            <button class="primary" type="button" onClick={() => void props.command("job_retry", { job: id, profile: profile(), browser: browser() || null }).then(() => {
              if (editingJob() === id) setEditingJob(undefined);
            })}>Retry with changes</button>
          </div>}
        </Show>
      </div>
    </li>;
  }

  return <>
    <header class="heading"><h1>Downloads</h1></header>
    <div class="queue-toolbar">
      <label class="search-label">Search downloads<input type="search" placeholder="Title, creator, or source" value={query()} onInput={event => { setQuery(event.currentTarget.value); setLimit(25); }} /></label>
      <button class="quiet" type="button" onClick={() => void props.command("queue_toggle", {})}>{props.snapshot.paused ? "Resume queue" : "Pause queue"}</button>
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
    <div class="downloads-list">
      <section class="results" aria-label="Download jobs">
        <header class="result-header"><h2>Running and queued</h2><span class="source-label">{working().length}</span></header>
        <ul class="job-list"><For each={working().map(job => job.id)} fallback={<li class="small-empty">No running or queued downloads</li>}>{row}</For></ul>
        <Show when={issues().length}>
          <header class="result-header"><h2>Needs attention</h2><span class="source-label">{issues().length}</span></header>
          <ul class="job-list"><For each={issues().map(job => job.id)}>{row}</For></ul>
        </Show>
        <Show when={history().length}>
          <Collapsible open={historyOpen()} onOpenChange={open => setHistoryToggle(open)}>
            <CollapsibleTrigger class="history-trigger">Download history <span>{history().length}</span></CollapsibleTrigger>
            <CollapsiblePanel>
              <ul class="job-list"><For each={history().slice(0, limit()).map(job => job.id)}>{row}</For></ul>
              <Show when={history().length > limit()}><button type="button" class="quiet more-history" onClick={() => setLimit(limit() + 25)}>Show more history</button></Show>
            </CollapsiblePanel>
          </Collapsible>
        </Show>
      </section>
    </div>
  </>;
}
