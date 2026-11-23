// OWNER: LNK-02
//
// dovo_downloads: background link downloads on iOS (docs/v1.2/player/LINK_VIDEOS.md). Only the
// app root (lib/wiring/) imports this library (rule D).

/// Saves direct video links in a background URLSession: HEAD, network cost, start, cancel,
/// progress and completion events.
library;

export 'src/link_downloads.dart'
    show
        DovoDownloads,
        LinkDownloadCancelled,
        LinkDownloadEvent,
        LinkDownloadFailed,
        LinkDownloadFailure,
        LinkDownloadFinished,
        LinkDownloadProgress,
        LinkHeadResult,
        NetworkCost,
        linkDownloadsEventChannel,
        linkDownloadsMethodChannel;
