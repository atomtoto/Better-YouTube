// Keep accepted destinations in step with YouTubeLink.swift. Pass the original URL through
// untouched so timestamps and any future parameters reach the app's authoritative parser.
//
// The hosts are narrower than the app's on purpose: the app reads a link it is handed, while this
// acts on its own on every youtube.com page. Only the sites people watch on open in the app;
// YouTube Studio, whose pages live under /channel/UC…, and YouTube's other tools stay in Safari.
globalThis.BetterYouTubeLinks = {
    appURL(value) {
        let url;
        try { url = new URL(value); } catch { return null; }
        if (!["http:", "https:"].includes(url.protocol)) return null;
        const host = url.hostname.toLowerCase();
        const watchingHosts = ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be", "www.youtu.be"];
        if (!watchingHosts.includes(host)) return null;
        const parts = url.pathname.split("/").filter(Boolean);
        const video = value => /^[A-Za-z0-9_-]{11}$/.test(value ?? "");
        // Three characters at least, or fewer outside the Latin alphabet. The path is still encoded.
        const handle = value => {
            try {
                return /^@(?=.{3}|.*[^\x00-\x7F])[\p{L}\p{M}\p{N}._·-]{1,30}$/u.test(decodeURIComponent(value ?? ""));
            } catch { return false; }
        };
        let supported = false;
        if (host === "youtu.be" || host === "www.youtu.be") {
            supported = video(parts[0]);
        } else {
            switch ((parts[0] ?? "").toLowerCase()) {
            case "watch": supported = video(url.searchParams.get("v")); break;
            case "shorts": case "live": case "v": case "e":
                supported = video(parts[1]); break;
            case "playlist": supported = /^[A-Za-z0-9_-]{2,64}$/.test(url.searchParams.get("list") ?? ""); break;
            case "channel": supported = /^UC[A-Za-z0-9_-]{22}$/.test(parts[1] ?? ""); break;
            default: supported = handle(parts[0]);
            }
        }
        return supported ? "betteryoutube://open?url=" + encodeURIComponent(url.href) : null;
    }
};
