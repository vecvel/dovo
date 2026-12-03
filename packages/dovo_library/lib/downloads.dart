// OWNER: LNK-02, SHR-09
//
// dovo_library's downloads folder (lib/src/downloads): background link downloads on iOS
// (docs/v1.2/player/LINK_VIDEOS.md) and resumable byte-range downloads (Share on Wi-Fi's saves,
// ENGINE_TODO §3B). Only the app root (lib/wiring/) imports this library (rule D).

/// Saves direct video links in a background URLSession: HEAD, network cost, start, cancel,
/// progress and completion events. Downloads files with resume over byte ranges.
library;

export 'src/downloads/link_downloads.dart'
    show
        DovoDownloads,
        LinkDownloadCancelled,
        LinkDownloadEvent,
        LinkDownloadExternalAction,
        LinkDownloadFailed,
        LinkDownloadFailure,
        LinkDownloadFinished,
        LinkDownloadProgress,
        LinkHeadResult,
        NetworkCost,
        linkDownloadsEventChannel,
        linkDownloadsMethodChannel;
export 'src/downloads/range_download.dart' show RangeDownloadException, RangeDownloadFailure, RangeDownloader;
