// dovo_library's downloads folder (lib/src/downloads): background link downloads on iOS
// and resumable byte-range downloads (Share on Wi-Fi's saves,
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
