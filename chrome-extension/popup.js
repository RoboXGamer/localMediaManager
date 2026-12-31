const statusEl = document.querySelector("#status");
const actionsEl = document.querySelector("#actions");
const listEl = document.querySelector("#list");
const extraWrap = document.querySelector("#extra-wrap");
const extraSummary = document.querySelector("#extra-summary");
const extraEl = document.querySelector("#extra");
const hintEl = document.querySelector("#hint");

async function inspectInstagramTab() {
  const path = location.pathname;
  const highlightMatch = path.match(/^\/stories\/highlights\/(\d+)\/?$/);
  const storyMatch = !highlightMatch ? path.match(/^\/stories\/([^/]+)(?:\/(\d+))?\/?$/) : null;
  const postMatch = path.match(/^\/(?:p|reel|reels|tv)\/([^/]+)\/?$/);

  const isStoryPage = Boolean(highlightMatch || storyMatch);
  const highlightId = highlightMatch ? highlightMatch[1] : null;
  const storyUser = storyMatch ? storyMatch[1] : null;
  const storyUserLower = storyUser ? storyUser.toLowerCase() : null;
  const currentStoryId = storyMatch && storyMatch[2] ? storyMatch[2] : null;
  const shortcode = postMatch ? postMatch[1] : null;

  const storyMap = new Map();
  const extraResults = [];
  let resolvedUserId = null;
  let source = "none";

  function safeUrl(raw) {
    if (typeof raw !== "string" || !raw.startsWith("https://")) return null;
    try {
      const url = new URL(raw);
      const isMediaHost = ["cdninstagram.com", "fbcdn.net"].some(
        domain => url.hostname === domain || url.hostname.endsWith("." + domain)
      );
      if (url.protocol !== "https:" || !isMediaHost || url.username || url.password || url.port) return null;
      return url;
    } catch {
      return null;
    }
  }

  function normalizeId(raw) {
    if (raw === null || raw === undefined) return null;
    const text = String(raw).split("_")[0];
    return /^\d+$/.test(text) ? text : null;
  }

  function stripByteRange(raw) {
    const [base, query] = raw.split("?", 2);
    if (!query) return base;
    const retained = query.split("&").filter(part => !/^(bytestart|byteend)=/.test(part)).join("&");
    return retained ? base + "?" + retained : base;
  }

  function decodeEfg(url) {
    const efg = url.searchParams.get("efg");
    if (!efg) return null;
    try {
      const normalized = efg.replace(/-/g, "+").replace(/_/g, "/").replace(/=+$/, "");
      const padded = normalized + "===".slice((normalized.length + 3) % 4);
      return JSON.parse(atob(padded));
    } catch {
      return null;
    }
  }

  function formatDimensions(width, height) {
    return width && height ? width + "×" + height : null;
  }

  function pickBestCandidate(candidates) {
    if (!Array.isArray(candidates)) return null;
    let best = null;
    let bestArea = -1;
    for (const candidate of candidates) {
      if (!candidate || typeof candidate.url !== "string" || !safeUrl(candidate.url)) continue;
      const area = (Number(candidate.width) || 0) * (Number(candidate.height) || 0);
      if (area > bestArea) {
        bestArea = area;
        best = candidate;
      }
    }
    return best;
  }

  function parseDashManifest(manifestXml) {
    if (typeof manifestXml !== "string" || !manifestXml.includes("<Representation")) return {};
    try {
      const doc = new DOMParser().parseFromString(manifestXml, "application/xml");
      let bestVideo = null;
      let bestAudio = null;
      for (const rep of doc.querySelectorAll("Representation")) {
        const rawUrl = rep.querySelector("BaseURL")?.textContent?.trim();
        if (!rawUrl || !safeUrl(rawUrl)) continue;
        const mime = (rep.getAttribute("mimeType") || rep.parentElement?.getAttribute("mimeType") || "").toLowerCase();
        const bandwidth = Number(rep.getAttribute("bandwidth")) || 0;
        const width = Number(rep.getAttribute("width")) || 0;
        const height = Number(rep.getAttribute("height")) || 0;
        if (mime.startsWith("video/") || (!mime && width > 0 && height > 0)) {
          if (!bestVideo || bandwidth > bestVideo.bandwidth) {
            bestVideo = { url: rawUrl, bandwidth, width, height };
          }
        } else if (mime.startsWith("audio/")) {
          if (!bestAudio || bandwidth > bestAudio.bandwidth) {
            bestAudio = { url: rawUrl, bandwidth };
          }
        }
      }
      return { bestVideo, bestAudio };
    } catch {
      return {};
    }
  }

  function scoreItem(entry) {
    if (entry.track === "original") return 3;
    if (entry.track === "dash-video") return 2;
    return 1;
  }

  function recordStoryItem(obj, fallbackUser, fallbackOrder = 0) {
    if (!obj || typeof obj !== "object") return false;
    const hasVideo = Array.isArray(obj.video_versions) && obj.video_versions.length > 0;
    const hasVideoUrl = typeof obj.video_url === "string" && Boolean(safeUrl(obj.video_url));
    const hasDash = typeof obj.video_dash_manifest === "string" && obj.video_dash_manifest.includes("<Representation");
    const hasPhoto = Array.isArray(obj.image_versions2?.candidates) && obj.image_versions2.candidates.length > 0;
    if (!hasVideo && !hasVideoUrl && !hasDash && !hasPhoto) return false;

    const itemUser = typeof obj.user?.username === "string" ? obj.user.username : fallbackUser;
    const itemUserLower = itemUser ? itemUser.toLowerCase() : null;
    if (storyUserLower && itemUserLower && itemUserLower !== storyUserLower) {
      return false;
    }

    const userId = normalizeId(obj.user?.pk ?? obj.user?.id ?? obj.owner?.id);
    if (!resolvedUserId && userId && (!storyUserLower || itemUserLower === storyUserLower)) {
      resolvedUserId = userId;
    }

    const mediaId = normalizeId(obj.pk ?? obj.id);
    if (!mediaId) return false;

    const isVideo = obj.media_type === 2 || hasVideo || hasVideoUrl || hasDash;
    const takenAt = Number(obj.taken_at) || 0;
    const isCurrent = Boolean(currentStoryId && mediaId === currentStoryId);

    let entry = null;
    let dashAudio = null;

    if (isVideo) {
      const bestVideo = pickBestCandidate(obj.video_versions);
      if (bestVideo) {
        entry = {
          url: bestVideo.url,
          kind: "video",
          track: "original",
          detail: [formatDimensions(bestVideo.width, bestVideo.height), "video + audio"].filter(Boolean).join(" · "),
          username: itemUser || storyUser,
          mediaId,
          takenAt,
          order: fallbackOrder,
          isCurrent,
        };
      } else if (hasVideoUrl) {
        entry = {
          url: obj.video_url,
          kind: "video",
          track: "original",
          detail: "video + audio",
          username: itemUser || storyUser,
          mediaId,
          takenAt,
          order: fallbackOrder,
          isCurrent,
        };
      } else if (hasDash) {
        const dash = parseDashManifest(obj.video_dash_manifest);
        if (dash.bestVideo) {
          entry = {
            url: dash.bestVideo.url,
            kind: "video",
            track: "dash-video",
            detail: [formatDimensions(dash.bestVideo.width, dash.bestVideo.height), "video only"].filter(Boolean).join(" · "),
            username: itemUser || storyUser,
            mediaId,
            takenAt,
            order: fallbackOrder,
            isCurrent,
          };
        }
        if (dash.bestAudio) {
          dashAudio = {
            url: dash.bestAudio.url,
            kind: "video",
            track: "dash-audio",
            detail: dash.bestAudio.bandwidth ? Math.round(dash.bestAudio.bandwidth / 1000) + " kbps audio only" : "audio only",
            username: itemUser || storyUser,
            mediaId,
            takenAt,
            order: fallbackOrder,
            isCurrent,
          };
        }
      }
    } else if (hasPhoto && (obj.media_type === 1 || !obj.media_type)) {
      const bestImage = pickBestCandidate(obj.image_versions2.candidates);
      if (bestImage) {
        entry = {
          url: bestImage.url,
          kind: "photo",
          track: "original",
          detail: formatDimensions(bestImage.width, bestImage.height) || "original photo",
          username: itemUser || storyUser,
          mediaId,
          takenAt,
          order: fallbackOrder,
          isCurrent,
        };
      }
    }

    if (!entry) return false;
    const existing = storyMap.get(mediaId);
    if (!existing || scoreItem(entry) > scoreItem(existing.primary)) {
      storyMap.set(mediaId, { primary: entry, audio: dashAudio });
    } else if (!existing.audio && dashAudio) {
      existing.audio = dashAudio;
    }
    return true;
  }

  function recordPostItem(obj) {
    if (!obj || typeof obj !== "object") return false;
    if (shortcode && obj.code !== shortcode) return false;
    const username = typeof obj.user?.username === "string" ? obj.user.username : null;
    const baseId = normalizeId(obj.pk ?? obj.id) || shortcode;
    const slides = Array.isArray(obj.carousel_media) && obj.carousel_media.length ? obj.carousel_media : [obj];
    let added = false;

    for (let i = 0; i < slides.length; i++) {
      const slide = slides[i];
      if (!slide || typeof slide !== "object") continue;
      const slideId = normalizeId(slide.pk ?? slide.id) || (baseId + "-" + (i + 1));
      const bestVideo = pickBestCandidate(slide.video_versions);
      if (bestVideo) {
        storyMap.set(slideId, {
          primary: {
            url: bestVideo.url,
            kind: "video",
            track: "original",
            detail: [formatDimensions(bestVideo.width, bestVideo.height), "video + audio"].filter(Boolean).join(" · "),
            username,
            mediaId: slideId,
            takenAt: Number(slide.taken_at) || 0,
            order: i,
            isCurrent: false,
          },
          audio: null,
        });
        added = true;
        continue;
      }
      if (typeof slide.video_url === "string" && safeUrl(slide.video_url)) {
        storyMap.set(slideId, {
          primary: {
            url: slide.video_url,
            kind: "video",
            track: "original",
            detail: "video + audio",
            username,
            mediaId: slideId,
            takenAt: Number(slide.taken_at) || 0,
            order: i,
            isCurrent: false,
          },
          audio: null,
        });
        added = true;
        continue;
      }
      const bestImage = pickBestCandidate(slide.image_versions2?.candidates);
      if (bestImage) {
        storyMap.set(slideId, {
          primary: {
            url: bestImage.url,
            kind: "photo",
            track: "original",
            detail: formatDimensions(bestImage.width, bestImage.height) || "original photo",
            username,
            mediaId: slideId,
            takenAt: Number(slide.taken_at) || 0,
            order: i,
            isCurrent: false,
          },
          audio: null,
        });
        added = true;
      }
    }
    return added;
  }

  function matchesReel(reel) {
    if (!reel || typeof reel !== "object" || !Array.isArray(reel.items)) return false;
    if (highlightId) {
      return String(reel.id ?? "") === "highlight:" + highlightId || String(reel.id ?? "") === highlightId;
    }
    if (storyUserLower) {
      const reelUser = typeof reel.user?.username === "string" ? reel.user.username.toLowerCase() : null;
      if (reelUser === storyUserLower) return true;
      if (currentStoryId && reel.items.some(item => normalizeId(item?.pk ?? item?.id) === currentStoryId)) return true;
    }
    return false;
  }

  function ingestReel(reel, sourceName) {
    if (!reel || !Array.isArray(reel.items)) return 0;
    const reelUser = typeof reel.user?.username === "string" ? reel.user.username : storyUser;
    const reelUserId = normalizeId(reel.user?.pk ?? reel.user?.id ?? reel.id);
    if (!resolvedUserId && reelUserId && (!highlightId)) resolvedUserId = reelUserId;
    let count = 0;
    for (let i = 0; i < reel.items.length; i++) {
      if (recordStoryItem(reel.items[i], reelUser, i)) count += 1;
    }
    if (count > 0 && source === "none") source = sourceName;
    return count;
  }

  function searchObject(root, sourceName, maxNodes = 2500) {
    if (!root || typeof root !== "object") return;
    const seen = new WeakSet();
    const queue = [{ value: root, depth: 0 }];
    let visited = 0;

    while (queue.length && visited < maxNodes) {
      const { value, depth } = queue.shift();
      if (!value || typeof value !== "object" || seen.has(value)) continue;
      if (typeof Node !== "undefined" && value instanceof Node) continue;
      if (value === window || value === document) continue;
      seen.add(value);
      visited += 1;

      if (isStoryPage) {
        if (matchesReel(value)) {
          ingestReel(value, sourceName);
          continue;
        }
        if (Array.isArray(value.reels_media)) {
          for (const reel of value.reels_media) {
            if (matchesReel(reel)) ingestReel(reel, sourceName);
          }
        }
        if (value.video_versions || value.video_dash_manifest || value.video_url ||
            (value.image_versions2 && (value.media_type === 1 || value.expiring_at))) {
          if (recordStoryItem(value, storyUser, storyMap.size)) {
            if (source === "none") source = sourceName;
          }
        }
      } else if (shortcode) {
        if (value.code === shortcode && (value.video_versions || value.video_url || value.image_versions2 || value.carousel_media)) {
          if (recordPostItem(value) && source === "none") source = sourceName;
        }
      }

      if (depth >= 12) continue;
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length && i < 80; i++) {
          if (value[i] && typeof value[i] === "object") {
            queue.push({ value: value[i], depth: depth + 1 });
          }
        }
        continue;
      }

      for (const key of Object.keys(value)) {
        if (key === "return" || key === "child" || key === "sibling" || key === "alternate" ||
            key === "stateNode" || key === "_owner" || key === "parentNode" || key === "ref") {
          continue;
        }
        let next;
        try {
          next = value[key];
        } catch {
          continue;
        }
        if (next && typeof next === "object") {
          queue.push({ value: next, depth: depth + 1 });
        }
      }
    }
  }

  async function apiGetJson(apiUrl) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 5000);
    try {
      const csrf = document.cookie.match(/(?:^|;\s*)csrftoken=([^;]+)/)?.[1] || "";
      const headers = {
        "X-IG-App-ID": "936619743392459",
        "X-Requested-With": "XMLHttpRequest",
      };
      if (csrf) headers["X-CSRFToken"] = decodeURIComponent(csrf);
      const response = await fetch(apiUrl, {
        credentials: "include",
        headers,
        signal: controller.signal,
      });
      if (!response.ok) return null;
      return await response.json();
    } catch {
      return null;
    } finally {
      clearTimeout(timer);
    }
  }

  // 1. Visible DOM media elements
  const visible = [...document.querySelectorAll("video, img")].flatMap(element => {
    const rect = element.getBoundingClientRect();
    const style = getComputedStyle(element);
    if (rect.width < 160 || rect.height < 160 || rect.bottom <= 0 || rect.right <= 0 ||
        rect.top >= innerHeight || rect.left >= innerWidth || style.visibility !== "visible") {
      return [];
    }
    return [{ element, url: element.currentSrc || element.src, kind: element.tagName === "VIDEO" ? "video" : "photo" }];
  });

  const hasBlobVideo = visible.some(item => item.kind === "video" && item.url && item.url.startsWith("blob:"));

  // 2. React fiber tree from visible media elements (MAIN world)
  for (const item of visible) {
    let fiber = null;
    for (const key of Object.keys(item.element)) {
      if (key.startsWith("__reactFiber$") || key.startsWith("__reactInternalInstance$")) {
        fiber = item.element[key];
        break;
      }
    }
    let hops = 0;
    while (fiber && hops < 60) {
      if (fiber.memoizedProps) {
        searchObject(fiber.memoizedProps, "fiber", 600);
      }
      fiber = fiber.return;
      hops += 1;
    }
  }

  // 3. Embedded Instagram JSON scripts
  if (isStoryPage || shortcode) {
    for (const script of document.querySelectorAll('script[type="application/json"]')) {
      const text = script.textContent;
      if (!text) continue;
      if (isStoryPage) {
        if (!text.includes("reels_media") && !text.includes("video_versions") && !text.includes("image_versions2")) continue;
        if (storyUserLower && !text.toLowerCase().includes(storyUserLower) && (!currentStoryId || !text.includes(currentStoryId))) continue;
      } else if (shortcode && !text.includes(shortcode)) {
        continue;
      }
      try {
        searchObject(JSON.parse(text), "script", 3500);
      } catch {
        // Ignore non-JSON or huge script errors.
      }
    }
  }

  // 4. Same-origin API lookup for the FULL Story / Highlight reel using active Chrome session
  if (isStoryPage && typeof fetch === "function") {
    let reelKey = highlightId ? "highlight:" + highlightId : resolvedUserId;

    if (!reelKey && currentStoryId) {
      const info = await apiGetJson("https://www.instagram.com/api/v1/media/" + encodeURIComponent(currentStoryId) + "/info/");
      const infoItems = Array.isArray(info?.items) ? info.items : [];
      for (let i = 0; i < infoItems.length; i++) {
        recordStoryItem(infoItems[i], storyUser, i);
      }
      if (infoItems.length && source === "none") source = "api-media";
      reelKey = resolvedUserId;
    }

    if (!reelKey && storyUser) {
      const profile = await apiGetJson(
        "https://www.instagram.com/api/v1/users/web_profile_info/?username=" + encodeURIComponent(storyUser)
      );
      const profileId = normalizeId(profile?.data?.user?.id);
      if (profileId) {
        resolvedUserId = profileId;
        reelKey = profileId;
      }
    }

    if (reelKey) {
      const reelsPayload = await apiGetJson(
        "https://www.instagram.com/api/v1/feed/reels_media/?reel_ids=" + encodeURIComponent(reelKey)
      );
      const reels = [];
      if (Array.isArray(reelsPayload?.reels_media)) reels.push(...reelsPayload.reels_media);
      if (reelsPayload?.reels && typeof reelsPayload.reels === "object") {
        for (const reel of Object.values(reelsPayload.reels)) reels.push(reel);
      }
      let apiCount = 0;
      for (const reel of reels) {
        apiCount += ingestReel(reel, "api-reel");
      }
      if (apiCount > 0) source = "api-reel";
    }
  }

  // 5. Collect primary items in chronological order (+ any paired DASH audio tracks)
  const sortedStoryEntries = [...storyMap.values()].sort((a, b) => {
    const tA = a.primary.takenAt || 0;
    const tB = b.primary.takenAt || 0;
    if (tA && tB && tA !== tB) return tA - tB;
    return (a.primary.order || 0) - (b.primary.order || 0);
  });

  const primaryItems = [];
  for (let i = 0; i < sortedStoryEntries.length; i++) {
    const item = sortedStoryEntries[i].primary;
    item.index = i + 1;
    primaryItems.push(item);
    if (sortedStoryEntries[i].audio) {
      const audio = sortedStoryEntries[i].audio;
      audio.index = i + 1;
      extraResults.push(audio);
    }
  }

  // 6. Direct visible media elements (fallback for photos/progressive videos not in storyMap)
  for (const item of visible) {
    if (!item.url || item.url.startsWith("blob:")) continue;
    const direct = {
      url: item.url,
      kind: item.kind,
      track: "direct",
      detail: item.kind === "video" ? "visible video" : "visible photo",
      username: storyUser,
      mediaId: currentStoryId || shortcode,
      isCurrent: Boolean(currentStoryId),
    };
    if (primaryItems.length === 0) {
      primaryItems.push(direct);
    } else {
      extraResults.push(direct);
    }
  }

  // 7. Loaded performance resource entries (captures all streamed .mp4 clips Chrome fetched)
  if ((hasBlobVideo || isStoryPage) && typeof performance?.getEntriesByType === "function") {
    const entries = performance.getEntriesByType("resource").slice().reverse();
    for (const entry of entries) {
      if (typeof entry?.name !== "string") continue;
      const url = safeUrl(entry.name);
      if (!url || !/\.mp4$/i.test(url.pathname)) continue;
      const cleaned = stripByteRange(entry.name);
      const efg = decodeEfg(url);
      const tag = typeof efg?.vencode_tag === "string" ? efg.vencode_tag : "";
      const isAudio = /audio|heaac|_aac_|mp4a/i.test(tag);
      const isVideo = Boolean(tag) && !isAudio;
      const resolution = tag.match(/(\d{3,4}x\d{3,4}|\d{3,4}p)/i)?.[1] || null;
      const stem = url.pathname.split("/").at(-1).replace(/\.mp4$/i, "");
      extraResults.push({
        url: cleaned,
        kind: "video",
        track: isAudio ? "loaded-audio" : isVideo ? "loaded-video" : "loaded",
        detail: isAudio
          ? "loaded audio stream"
          : isVideo
            ? [resolution, "loaded video stream"].filter(Boolean).join(" · ")
            : "loaded stream",
        username: storyUser,
        mediaId: stem.slice(0, 24),
        isCurrent: false,
      });
    }
  }

  return {
    items: primaryItems,
    extra: extraResults,
    source,
    isStoryPage,
    hasBlobVideo,
  };
}

function destination(item, totalPrimary) {
  let url;
  try {
    url = new URL(item.url);
  } catch {
    return null;
  }
  const isMediaHost = ["cdninstagram.com", "fbcdn.net"].some(
    domain => url.hostname === domain || url.hostname.endsWith("." + domain)
  );
  if (url.protocol !== "https:" || !isMediaHost || url.username || url.password || url.port) return null;

  const filename = url.pathname.split("/").at(-1);
  const extension = filename.match(/\.(mp4|webm|jpe?g|png|webp|avif)$/i)?.[1].toLowerCase();
  if (!extension || (item.kind === "video") !== ["mp4", "webm"].includes(extension)) return null;

  const sanitize = value => String(value || "").replace(/[^a-z0-9._-]/gi, "_").slice(0, 48);
  const parts = ["instagram"];
  if (item.username) parts.push(sanitize(item.username));
  if (item.index && totalPrimary > 1) parts.push(String(item.index).padStart(2, "0"));
  if (item.mediaId) parts.push(sanitize(item.mediaId));
  if (item.track === "dash-audio" || item.track === "loaded-audio") {
    parts.push("audio");
  } else if (item.track === "dash-video" || item.track === "loaded-video") {
    parts.push("video");
  }
  if (!item.username && !item.mediaId) {
    parts.push(filename.slice(0, -(extension.length + 1)).replace(/[^a-z0-9_-]/gi, "_").slice(0, 72));
  }
  return "Local Media Manager/Instagram/" + parts.join("-") + "." + extension;
}

function buttonLabel(item, index, totalPrimary, isExtra) {
  if (!isExtra && item.track === "original") {
    const kindWord = item.kind === "video" ? "video" : "photo";
    const prefix = totalPrimary > 1 ? `Save clip ${index} (${kindWord})` : `Save original ${kindWord}`;
    return item.isCurrent ? prefix + " · current" : prefix;
  }
  if (item.track === "dash-video") return `Save clip ${item.index || index} video stream`;
  if (item.track === "dash-audio") return `Save clip ${item.index || index} audio track`;
  if (item.track === "loaded-video") return `Save loaded video ${index}`;
  if (item.track === "loaded-audio") return `Save loaded audio ${index}`;
  if (item.track === "loaded") return `Save loaded clip ${index}`;
  return `Save ${item.kind} ${index}`;
}

function dedupeByPath(items, seenPaths) {
  const output = [];
  for (const item of items) {
    let key;
    try {
      key = new URL(item.url).pathname;
    } catch {
      continue;
    }
    if (seenPaths.has(key)) continue;
    seenPaths.add(key);
    output.push(item);
  }
  return output;
}

function makeDownloadButton(item, label, filename, isCurrent) {
  const button = document.createElement("button");
  button.textContent = label;
  if (isCurrent) button.className = "current";
  if (item.detail) {
    const detail = document.createElement("small");
    detail.textContent = item.detail;
    button.append(detail);
  }
  button.addEventListener("click", async () => {
    button.disabled = true;
    try {
      await chrome.downloads.download({ url: item.url, filename, conflictAction: "uniquify" });
      statusEl.textContent = "Download started to Local Media Manager/Instagram.";
    } catch {
      statusEl.textContent = "Chrome could not start the download.";
    } finally {
      button.disabled = false;
    }
  });
  return button;
}

function delay(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

async function showMedia() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const page = new URL(tab?.url || "about:blank");
  if (page.origin !== "https://www.instagram.com" && page.origin !== "https://instagram.com") {
    statusEl.textContent = "Open an Instagram post, Reel, or Story first.";
    return;
  }

  let payload;
  try {
    [{ result: payload }] = await chrome.scripting.executeScript({
      target: { tabId: tab.id },
      world: "MAIN",
      func: inspectInstagramTab,
    });
  } catch {
    [{ result: payload }] = await chrome.scripting.executeScript({
      target: { tabId: tab.id },
      func: inspectInstagramTab,
    });
  }

  const seenPaths = new Set();
  const primary = dedupeByPath(Array.isArray(payload?.items) ? payload.items : [], seenPaths)
    .map(item => ({ item, filename: destination(item, payload?.items?.length || 1) }))
    .filter(entry => Boolean(entry.filename));

  const extra = dedupeByPath(Array.isArray(payload?.extra) ? payload.extra : [], seenPaths)
    .map(item => ({ item, filename: destination(item, 1) }))
    .filter(entry => Boolean(entry.filename));

  if (primary.length === 0 && extra.length === 0) {
    statusEl.textContent = "No downloadable photo or video found. Start playing the Story/Reel and click again.";
    return;
  }

  // Render primary clips (+ Save all button when multiple clips exist)
  if (primary.length > 1) {
    const saveAll = document.createElement("button");
    saveAll.className = "primary";
    saveAll.textContent = `Save all ${primary.length} clips`;
    saveAll.addEventListener("click", async () => {
      saveAll.disabled = true;
      let started = 0;
      for (let i = 0; i < primary.length; i++) {
        statusEl.textContent = `Starting download ${i + 1} of ${primary.length}…`;
        try {
          await chrome.downloads.download({
            url: primary[i].item.url,
            filename: primary[i].filename,
            conflictAction: "uniquify",
          });
          started += 1;
        } catch {
          // Keep downloading the remaining clips.
        }
        if (i + 1 < primary.length) await delay(250);
      }
      statusEl.textContent = `Started ${started} of ${primary.length} downloads in Local Media Manager/Instagram.`;
      saveAll.disabled = false;
    });
    actionsEl.append(saveAll);
  }

  for (let i = 0; i < primary.length; i++) {
    const { item, filename } = primary[i];
    const label = buttonLabel(item, i + 1, primary.length, false);
    listEl.append(makeDownloadButton(item, label, filename, primary.length > 1 && item.isCurrent));
  }

  // Render extra/loaded streams (expanded automatically if no primary clips or DASH-only video)
  if (extra.length > 0) {
    const hasDashOnly = primary.some(p => p.item.track === "dash-video");
    extraWrap.hidden = false;
    extraWrap.open = primary.length === 0 || hasDashOnly;
    extraSummary.textContent = primary.length === 0
      ? `Loaded streams (${extra.length})`
      : `Other loaded streams (${extra.length})`;

    if (primary.length === 0 && extra.length > 1) {
      const saveAllExtra = document.createElement("button");
      saveAllExtra.className = "primary";
      saveAllExtra.textContent = `Save all ${extra.length} loaded streams`;
      saveAllExtra.addEventListener("click", async () => {
        saveAllExtra.disabled = true;
        let started = 0;
        for (let i = 0; i < extra.length; i++) {
          statusEl.textContent = `Starting download ${i + 1} of ${extra.length}…`;
          try {
            await chrome.downloads.download({
              url: extra[i].item.url,
              filename: extra[i].filename,
              conflictAction: "uniquify",
            });
            started += 1;
          } catch {
            // Keep downloading the remaining streams.
          }
          if (i + 1 < extra.length) await delay(250);
        }
        statusEl.textContent = `Started ${started} of ${extra.length} downloads in Local Media Manager/Instagram.`;
        saveAllExtra.disabled = false;
      });
      actionsEl.append(saveAllExtra);
    }

    for (let i = 0; i < extra.length; i++) {
      const { item, filename } = extra[i];
      const label = buttonLabel(item, i + 1, 1, true);
      extraEl.append(makeDownloadButton(item, label, filename, false));
    }
  }

  if (primary.length > 0) {
    const originals = primary.filter(p => p.item.track === "original").length;
    if (originals === primary.length) {
      statusEl.textContent = primary.length === 1
        ? "Original file ready to save to Local Media Manager."
        : `Found ${primary.length} original clips ready to save.`;
    } else {
      statusEl.textContent = `Found ${primary.length} clip${primary.length === 1 ? "" : "s"}.`;
      hintEl.textContent = "Some clips are separate video/audio streams. Check Other loaded streams for paired audio tracks.";
      hintEl.hidden = false;
    }
  } else {
    statusEl.textContent = `Found ${extra.length} loaded stream${extra.length === 1 ? "" : "s"}.`;
    hintEl.textContent = "Could not load the full Story list yet. Loaded streams include video and audio chunks Chrome fetched (and adjacent Stories).";
    hintEl.hidden = false;
  }
}

showMedia().catch(() => {
  statusEl.textContent = "Could not inspect this tab. Reload Instagram and try again.";
});
