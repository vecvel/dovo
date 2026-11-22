// Danaview's own icons, drawn on a 24-unit grid with a 1.8-unit rounded stroke and filled
// accents, in the language of the tab glyphs (DanaviewTabGlyph).
//
// Each icon is SVG path data: these strings are the source, and
// `scripts/icons/export_svgs.sh` writes them to `assets/icons/svg/<name>.svg` (a test fails when
// the two differ). Add an icon by giving it the next code point of its group, a constant
// below and its drawing in [DanaviewIcons.drawings]; then run the script.
import 'package:flutter/widgets.dart';

import 'danaview_icon_data.dart';

const _f = danaviewIconFontFamily;

/// Danaview's own icons. Use them anywhere an [IconData] goes, and draw them with
/// [DanaviewIcon] (the kit's components already do). Each meaning has one icon: pick by
/// meaning (the docs say what each one is for), not by looks.
abstract final class DanaviewIcons {
  // Media and file types.

  /// A video: a screen with a play mark.
  static const DanaviewIconData video = DanaviewIconData(IconData(0xE000, fontFamily: _f));

  /// Videos as a collection (a tab, a filter, a video playlist): stacked screens.
  static const DanaviewIconData videos = DanaviewIconData(IconData(0xE001, fontFamily: _f));

  /// A photo: a frame with a hill and the sun.
  static const DanaviewIconData photo = DanaviewIconData(IconData(0xE002, fontFamily: _f));

  /// Photos as a collection (the Photos tab, an album, the photo library): stacked frames.
  static const DanaviewIconData photos = DanaviewIconData(IconData(0xE003, fontFamily: _f));

  /// A Live Photo: a dot in a ring inside a dotted ring.
  static const DanaviewIconData livePhoto = DanaviewIconData(IconData(0xE004, fontFamily: _f));

  /// Saving as a photo: a frame with a plus at its corner.
  static const DanaviewIconData photoAdd = DanaviewIconData(IconData(0xE005, fontFamily: _f));

  /// A photo that can't be shown: a slashed frame.
  static const DanaviewIconData photoOff = DanaviewIconData(IconData(0xE006, fontFamily: _f));

  /// Any file: a page with a folded corner.
  static const DanaviewIconData file = DanaviewIconData(IconData(0xE007, fontFamily: _f));

  /// A document, and documents as a kind (the Documents tab, a filter): a page with lines.
  static const DanaviewIconData document = DanaviewIconData(IconData(0xE008, fontFamily: _f));

  /// A plain-text file: a page with a T.
  static const DanaviewIconData text = DanaviewIconData(IconData(0xE009, fontFamily: _f));

  /// A PDF: a page with a P.
  static const DanaviewIconData pdf = DanaviewIconData(IconData(0xE00A, fontFamily: _f));

  /// A word-processor document: a page with a W.
  static const DanaviewIconData word = DanaviewIconData(IconData(0xE00B, fontFamily: _f));

  /// A spreadsheet or a delimited table (CSV): a page with a grid.
  static const DanaviewIconData excel = DanaviewIconData(IconData(0xE00C, fontFamily: _f));

  /// A presentation: a page with a pie chart.
  static const DanaviewIconData powerpoint = DanaviewIconData(IconData(0xE00D, fontFamily: _f));

  /// Audio, an audio file or an audio track: a pair of notes.
  static const DanaviewIconData audio = DanaviewIconData(IconData(0xE00E, fontFamily: _f));

  /// A folder.
  static const DanaviewIconData folder = DanaviewIconData(IconData(0xE00F, fontFamily: _f));

  /// An open folder: open and browse a folder, or pick files.
  static const DanaviewIconData folderOpen = DanaviewIconData(IconData(0xE010, fontFamily: _f));

  /// A new folder: a folder with a plus.
  static const DanaviewIconData folderAdd = DanaviewIconData(IconData(0xE011, fontFamily: _f));

  /// A folder that is missing or can't be opened: a slashed folder.
  static const DanaviewIconData folderOff = DanaviewIconData(IconData(0xE012, fontFamily: _f));

  /// Move to a folder: a folder with an arrow.
  static const DanaviewIconData move = DanaviewIconData(IconData(0xE013, fontFamily: _f));

  /// The top level of the Danaview folders: a house.
  static const DanaviewIconData home = DanaviewIconData(IconData(0xE014, fontFamily: _f));

  /// A playlist: lines with a note.
  static const DanaviewIconData playlist = DanaviewIconData(IconData(0xE015, fontFamily: _f));

  /// Add to a playlist, or a new playlist: lines with a plus.
  static const DanaviewIconData playlistAdd = DanaviewIconData(IconData(0xE016, fontFamily: _f));

  /// Remove from a playlist: lines with a minus.
  static const DanaviewIconData playlistRemove = DanaviewIconData(IconData(0xE017, fontFamily: _f));

  /// The play queue (Up next): lines with a play mark.
  static const DanaviewIconData queue = DanaviewIconData(IconData(0xE018, fontFamily: _f));

  /// Add to the end of the queue: a stacked screen with a plus.
  static const DanaviewIconData addToQueue = DanaviewIconData(IconData(0xE019, fontFamily: _f));

  /// Play next: a stacked screen with a play mark.
  static const DanaviewIconData playNext = DanaviewIconData(IconData(0xE01A, fontFamily: _f));

  /// An editor project: a clapperboard.
  static const DanaviewIconData project = DanaviewIconData(IconData(0xE01B, fontFamily: _f));

  /// The video editor (the Edit tab's glyph): a page with a pencil.
  static const DanaviewIconData editor = DanaviewIconData(IconData(0xE01C, fontFamily: _f));

  /// The library (the Library tab's glyph): a page with a play mark.
  static const DanaviewIconData library = DanaviewIconData(IconData(0xE01D, fontFamily: _f));

  /// A link (URL): two chain links.
  static const DanaviewIconData link = DanaviewIconData(IconData(0xE01E, fontFamily: _f));

  /// The internet, a web address or a server: a globe.
  static const DanaviewIconData web = DanaviewIconData(IconData(0xE01F, fontFamily: _f));

  /// A live stream or a non-web link: a broadcast mark.
  static const DanaviewIconData stream = DanaviewIconData(IconData(0xE020, fontFamily: _f));

  /// A library folder of videos (a folder added to the library, the Folders root): a folder with
  /// a play mark.
  static const DanaviewIconData folderVideo = DanaviewIconData(IconData(0xE021, fontFamily: _f));

  /// The app's own video storage on this device ("On This Device"): a phone with a play mark on
  /// its screen.
  static const DanaviewIconData device = DanaviewIconData(IconData(0xE022, fontFamily: _f));

  // Actions.

  /// Play.
  static const DanaviewIconData play = DanaviewIconData(IconData(0xE100, fontFamily: _f));

  /// Pause.
  static const DanaviewIconData pause = DanaviewIconData(IconData(0xE101, fontFamily: _f));

  /// Stop.
  static const DanaviewIconData stop = DanaviewIconData(IconData(0xE102, fontFamily: _f));

  /// Play again from the start: a circling arrow round a play mark.
  static const DanaviewIconData replay = DanaviewIconData(IconData(0xE103, fontFamily: _f));

  /// Skip to the next item.
  static const DanaviewIconData skipNext = DanaviewIconData(IconData(0xE104, fontFamily: _f));

  /// Skip to the previous item.
  static const DanaviewIconData skipPrevious = DanaviewIconData(IconData(0xE105, fontFamily: _f));

  /// Skip forward in time.
  static const DanaviewIconData seekForward = DanaviewIconData(IconData(0xE106, fontFamily: _f));

  /// Skip back in time.
  static const DanaviewIconData seekBack = DanaviewIconData(IconData(0xE107, fontFamily: _f));

  /// Shuffle.
  static const DanaviewIconData shuffle = DanaviewIconData(IconData(0xE108, fontFamily: _f));

  /// Repeat all.
  static const DanaviewIconData repeat = DanaviewIconData(IconData(0xE109, fontFamily: _f));

  /// Repeat one.
  static const DanaviewIconData repeatOne = DanaviewIconData(IconData(0xE10A, fontFamily: _f));

  /// Add or new.
  static const DanaviewIconData add = DanaviewIconData(IconData(0xE10B, fontFamily: _f));

  /// Remove or decrease: a minus.
  static const DanaviewIconData remove = DanaviewIconData(IconData(0xE10C, fontFamily: _f));

  /// Close or cancel.
  static const DanaviewIconData close = DanaviewIconData(IconData(0xE10D, fontFamily: _f));

  /// Clear a field or a value: a filled circle with an x cut out.
  static const DanaviewIconData clear = DanaviewIconData(IconData(0xE10E, fontFamily: _f));

  /// Back (mirrored in right-to-left text).
  static const DanaviewIconData back = DanaviewIconData(IconData(0xE10F, fontFamily: _f, matchTextDirection: true));

  /// Opens a page or goes forward (mirrored in right-to-left text).
  static const DanaviewIconData chevronRight = DanaviewIconData(IconData(0xE110, fontFamily: _f, matchTextDirection: true));

  /// Goes backward (mirrored in right-to-left text).
  static const DanaviewIconData chevronLeft = DanaviewIconData(IconData(0xE111, fontFamily: _f, matchTextDirection: true));

  /// Expands, or opens a menu below.
  static const DanaviewIconData chevronDown = DanaviewIconData(IconData(0xE112, fontFamily: _f));

  /// Collapses.
  static const DanaviewIconData chevronUp = DanaviewIconData(IconData(0xE113, fontFamily: _f));

  /// More actions.
  static const DanaviewIconData more = DanaviewIconData(IconData(0xE114, fontFamily: _f));

  /// Share: a box with an arrow up.
  static const DanaviewIconData share = DanaviewIconData(IconData(0xE115, fontFamily: _f));

  /// Delete: a bin.
  static const DanaviewIconData delete = DanaviewIconData(IconData(0xE116, fontFamily: _f));

  /// Add to Favourites: a star.
  static const DanaviewIconData favourite = DanaviewIconData(IconData(0xE117, fontFamily: _f));

  /// In Favourites: a filled star.
  static const DanaviewIconData favouriteFilled = DanaviewIconData(IconData(0xE118, fontFamily: _f));

  /// Information, details or About: an i in a circle.
  static const DanaviewIconData info = DanaviewIconData(IconData(0xE119, fontFamily: _f));

  /// An error: an exclamation mark in a circle.
  static const DanaviewIconData error = DanaviewIconData(IconData(0xE11A, fontFamily: _f));

  /// A warning: an exclamation mark in a triangle.
  static const DanaviewIconData warning = DanaviewIconData(IconData(0xE11B, fontFamily: _f));

  /// Done or succeeded: a check in a circle.
  static const DanaviewIconData checkCircle = DanaviewIconData(IconData(0xE11C, fontFamily: _f));

  /// Skipped, or remove from a list: a minus in a circle.
  static const DanaviewIconData removeCircle = DanaviewIconData(IconData(0xE11D, fontFamily: _f));

  /// Confirm, save or selected: a check mark.
  static const DanaviewIconData check = DanaviewIconData(IconData(0xE11E, fontFamily: _f));

  /// Rotate clockwise.
  static const DanaviewIconData rotateRight = DanaviewIconData(IconData(0xE11F, fontFamily: _f));

  /// Rotate anticlockwise.
  static const DanaviewIconData rotateLeft = DanaviewIconData(IconData(0xE120, fontFamily: _f));

  /// Turn upside down (rotate 180 degrees): a U-turn arrow.
  static const DanaviewIconData rotateUpsideDown = DanaviewIconData(IconData(0xE121, fontFamily: _f));

  /// Zoom in.
  static const DanaviewIconData zoomIn = DanaviewIconData(IconData(0xE122, fontFamily: _f));

  /// Zoom out.
  static const DanaviewIconData zoomOut = DanaviewIconData(IconData(0xE123, fontFamily: _f));

  /// Search.
  static const DanaviewIconData search = DanaviewIconData(IconData(0xE124, fontFamily: _f));

  /// Filter and sort: sliders.
  static const DanaviewIconData filter = DanaviewIconData(IconData(0xE125, fontFamily: _f));

  /// No results for the filters: slashed sliders.
  static const DanaviewIconData filterOff = DanaviewIconData(IconData(0xE126, fontFamily: _f));

  /// Sort: lines of falling length.
  static const DanaviewIconData sort = DanaviewIconData(IconData(0xE127, fontFamily: _f));

  /// The sort order, or reverse it: arrows up and down.
  static const DanaviewIconData sortOrder = DanaviewIconData(IconData(0xE128, fontFamily: _f));

  /// Settings: a gear.
  static const DanaviewIconData settings = DanaviewIconData(IconData(0xE129, fontFamily: _f));

  /// Import into Danaview: an arrow down into a tray.
  static const DanaviewIconData import = DanaviewIconData(IconData(0xE12A, fontFamily: _f));

  /// Save out of Danaview: an arrow up out of a tray.
  static const DanaviewIconData export = DanaviewIconData(IconData(0xE12B, fontFamily: _f));

  /// Download.
  static const DanaviewIconData download = DanaviewIconData(IconData(0xE12C, fontFamily: _f));

  /// Upload.
  static const DanaviewIconData upload = DanaviewIconData(IconData(0xE12D, fontFamily: _f));

  /// Edit or rename: a pencil.
  static const DanaviewIconData edit = DanaviewIconData(IconData(0xE12E, fontFamily: _f));

  /// Edit a photo: a wand with sparkles.
  static const DanaviewIconData editPhoto = DanaviewIconData(IconData(0xE12F, fontFamily: _f));

  /// AI features: sparkles.
  static const DanaviewIconData ai = DanaviewIconData(IconData(0xE130, fontFamily: _f));

  /// Sign: a signature on a line.
  static const DanaviewIconData sign = DanaviewIconData(IconData(0xE131, fontFamily: _f));

  /// Annotate: lines with a pencil.
  static const DanaviewIconData annotate = DanaviewIconData(IconData(0xE132, fontFamily: _f));

  /// The pen tool: a pen nib.
  static const DanaviewIconData pen = DanaviewIconData(IconData(0xE133, fontFamily: _f));

  /// The highlighter: a marker over a line.
  static const DanaviewIconData highlighter = DanaviewIconData(IconData(0xE134, fontFamily: _f));

  /// The text tool: a T.
  static const DanaviewIconData textTool = DanaviewIconData(IconData(0xE135, fontFamily: _f));

  /// Underline.
  static const DanaviewIconData underline = DanaviewIconData(IconData(0xE136, fontFamily: _f));

  /// Strike through.
  static const DanaviewIconData strikethrough = DanaviewIconData(IconData(0xE137, fontFamily: _f));

  /// The eraser.
  static const DanaviewIconData eraser = DanaviewIconData(IconData(0xE138, fontFamily: _f));

  /// The select tool: a pointer.
  static const DanaviewIconData select = DanaviewIconData(IconData(0xE139, fontFamily: _f));

  /// Merge: two lines joining into one.
  static const DanaviewIconData merge = DanaviewIconData(IconData(0xE13A, fontFamily: _f));

  /// Split: one line parting into two.
  static const DanaviewIconData split = DanaviewIconData(IconData(0xE13B, fontFamily: _f));

  /// Organise pages: tiles with a plus.
  static const DanaviewIconData organise = DanaviewIconData(IconData(0xE13C, fontFamily: _f));

  /// A grid of tiles: pages as thumbnails, or everything (the All filter).
  static const DanaviewIconData grid = DanaviewIconData(IconData(0xE13D, fontFamily: _f));

  /// Compress a file (make it smaller): a page with arrows pressing on a line.
  static const DanaviewIconData compress = DanaviewIconData(IconData(0xE13E, fontFamily: _f));

  /// Copy (to the clipboard or to another folder): two sheets.
  static const DanaviewIconData copy = DanaviewIconData(IconData(0xE13F, fontFamily: _f));

  /// Duplicate or extract a copy: two sheets with a plus.
  static const DanaviewIconData duplicate = DanaviewIconData(IconData(0xE140, fontFamily: _f));

  /// Paste: a clipboard.
  static const DanaviewIconData paste = DanaviewIconData(IconData(0xE141, fontFamily: _f));

  /// Nothing to paste: a slashed clipboard.
  static const DanaviewIconData pasteOff = DanaviewIconData(IconData(0xE142, fontFamily: _f));

  /// Open in another app: a box with an arrow out.
  static const DanaviewIconData openExternal = DanaviewIconData(IconData(0xE143, fontFamily: _f));

  /// Undo.
  static const DanaviewIconData undo = DanaviewIconData(IconData(0xE144, fontFamily: _f));

  /// Redo.
  static const DanaviewIconData redo = DanaviewIconData(IconData(0xE145, fontFamily: _f));

  /// Refresh or try again: two circling arrows.
  static const DanaviewIconData refresh = DanaviewIconData(IconData(0xE146, fontFamily: _f));

  /// Reset or undo all changes: a circling arrow round a dot.
  static const DanaviewIconData reset = DanaviewIconData(IconData(0xE147, fontFamily: _f));

  /// History or recently played: a clock with a circling arrow.
  static const DanaviewIconData history = DanaviewIconData(IconData(0xE148, fontFamily: _f));

  /// Drag to reorder: two columns of dots.
  static const DanaviewIconData dragHandle = DanaviewIconData(IconData(0xE149, fontFamily: _f));

  /// Select all: a checked box.
  static const DanaviewIconData selectAll = DanaviewIconData(IconData(0xE14A, fontFamily: _f));

  /// Select none: a dashed box.
  static const DanaviewIconData deselect = DanaviewIconData(IconData(0xE14B, fontFamily: _f));

  /// Contents or an outline: a bulleted list.
  static const DanaviewIconData contents = DanaviewIconData(IconData(0xE14C, fontFamily: _f));

  /// Fit to the screen: a page between corners.
  static const DanaviewIconData fitPage = DanaviewIconData(IconData(0xE14D, fontFamily: _f));

  /// Preview or show: an eye.
  static const DanaviewIconData preview = DanaviewIconData(IconData(0xE14E, fontFamily: _f));

  /// Save as a new file, or load a file: a page with a plus.
  static const DanaviewIconData fileAdd = DanaviewIconData(IconData(0xE14F, fontFamily: _f));

  /// Replace a file: a page with swap arrows.
  static const DanaviewIconData fileReplace = DanaviewIconData(IconData(0xE150, fontFamily: _f));

  /// Clean up or clear stored data: a broom.
  static const DanaviewIconData clean = DanaviewIconData(IconData(0xE151, fontFamily: _f));

  /// Pick a colour from the screen: an eyedropper.
  static const DanaviewIconData eyedropper = DanaviewIconData(IconData(0xE152, fontFamily: _f));

  // Player.

  /// Playback speed: a dial round a play mark.
  static const DanaviewIconData playbackSpeed = DanaviewIconData(IconData(0xE200, fontFamily: _f));

  /// Subtitles.
  static const DanaviewIconData subtitles = DanaviewIconData(IconData(0xE201, fontFamily: _f));

  /// Subtitles off.
  static const DanaviewIconData subtitlesOff = DanaviewIconData(IconData(0xE202, fontFamily: _f));

  /// Set the loop start (A).
  static const DanaviewIconData loopStart = DanaviewIconData(IconData(0xE203, fontFamily: _f));

  /// Set the loop end (B).
  static const DanaviewIconData loopEnd = DanaviewIconData(IconData(0xE204, fontFamily: _f));

  /// Step back one frame.
  static const DanaviewIconData frameBack = DanaviewIconData(IconData(0xE205, fontFamily: _f));

  /// Step forward one frame.
  static const DanaviewIconData frameForward = DanaviewIconData(IconData(0xE206, fontFamily: _f));

  /// Lock (controls, a protected PDF).
  static const DanaviewIconData lock = DanaviewIconData(IconData(0xE207, fontFamily: _f));

  /// Unlock.
  static const DanaviewIconData unlock = DanaviewIconData(IconData(0xE208, fontFamily: _f));

  /// Picture in picture.
  static const DanaviewIconData pip = DanaviewIconData(IconData(0xE209, fontFamily: _f));

  /// AirPlay: a screen with a triangle.
  static const DanaviewIconData airplay = DanaviewIconData(IconData(0xE20A, fontFamily: _f));

  /// Low brightness: a small sun.
  static const DanaviewIconData brightnessLow = DanaviewIconData(IconData(0xE20B, fontFamily: _f));

  /// High brightness: a sun.
  static const DanaviewIconData brightnessHigh = DanaviewIconData(IconData(0xE20C, fontFamily: _f));

  /// Muted: a speaker with an x.
  static const DanaviewIconData volumeMuted = DanaviewIconData(IconData(0xE20D, fontFamily: _f));

  /// No volume: a silent speaker.
  static const DanaviewIconData volumeNone = DanaviewIconData(IconData(0xE20E, fontFamily: _f));

  /// Low volume: a speaker with one wave.
  static const DanaviewIconData volumeLow = DanaviewIconData(IconData(0xE20F, fontFamily: _f));

  /// High volume: a speaker with two waves.
  static const DanaviewIconData volumeHigh = DanaviewIconData(IconData(0xE210, fontFamily: _f));

  /// Full screen.
  static const DanaviewIconData fullscreen = DanaviewIconData(IconData(0xE211, fontFamily: _f));

  /// Leave full screen.
  static const DanaviewIconData fullscreenExit = DanaviewIconData(IconData(0xE212, fontFamily: _f));

  /// Rotate the screen: a phone between circling arrows.
  static const DanaviewIconData orientation = DanaviewIconData(IconData(0xE213, fontFamily: _f));

  /// Background audio: headphones.
  static const DanaviewIconData headphones = DanaviewIconData(IconData(0xE214, fontFamily: _f));

  /// Audio and equalizer, or now playing: level bars.
  static const DanaviewIconData equalizer = DanaviewIconData(IconData(0xE215, fontFamily: _f));

  /// Colour (brightness, contrast, saturation): a half-filled circle.
  static const DanaviewIconData colour = DanaviewIconData(IconData(0xE216, fontFamily: _f));

  /// Sleep timer: a crescent moon.
  static const DanaviewIconData sleepTimer = DanaviewIconData(IconData(0xE217, fontFamily: _f));

  /// Keyboard shortcuts, or typing: a keyboard.
  static const DanaviewIconData keyboard = DanaviewIconData(IconData(0xE218, fontFamily: _f));

  /// A custom setting: vertical sliders.
  static const DanaviewIconData adjust = DanaviewIconData(IconData(0xE219, fontFamily: _f));

  /// The waveform of a clip (the editor's waveform cache): level bars in a clip.
  static const DanaviewIconData waveform = DanaviewIconData(IconData(0xE21A, fontFamily: _f));

  // Device and tools.

  /// The internet speed test: a speedometer.
  static const DanaviewIconData speedTest = DanaviewIconData(IconData(0xE300, fontFamily: _f));

  /// Storage: stacked drives.
  static const DanaviewIconData storage = DanaviewIconData(IconData(0xE301, fontFamily: _f));

  /// The network, or checking a stream: radio waves.
  static const DanaviewIconData network = DanaviewIconData(IconData(0xE302, fontFamily: _f));

  /// No connection: slashed radio waves.
  static const DanaviewIconData networkOff = DanaviewIconData(IconData(0xE303, fontFamily: _f));

  /// A server that can't be reached: a slashed cloud.
  static const DanaviewIconData cloudOff = DanaviewIconData(IconData(0xE304, fontFamily: _f));

  /// The profile: a person.
  static const DanaviewIconData profile = DanaviewIconData(IconData(0xE305, fontFamily: _f));

  /// Remove the profile: a person with a minus.
  static const DanaviewIconData personRemove = DanaviewIconData(IconData(0xE306, fontFamily: _f));

  /// Privacy: a shield with a check.
  static const DanaviewIconData privacy = DanaviewIconData(IconData(0xE307, fontFamily: _f));

  /// Help: a question mark in a circle.
  static const DanaviewIconData help = DanaviewIconData(IconData(0xE308, fontFamily: _f));

  /// Open-source licences: a certificate with a seal.
  static const DanaviewIconData licences = DanaviewIconData(IconData(0xE309, fontFamily: _f));

  /// Terms and legal text: scales.
  static const DanaviewIconData legal = DanaviewIconData(IconData(0xE30A, fontFamily: _f));

  /// Email: an envelope.
  static const DanaviewIconData mail = DanaviewIconData(IconData(0xE30B, fontFamily: _f));

  /// A phone number: a handset.
  static const DanaviewIconData phone = DanaviewIconData(IconData(0xE30C, fontFamily: _f));

  /// A date: a calendar.
  static const DanaviewIconData calendar = DanaviewIconData(IconData(0xE30D, fontFamily: _f));

  /// A birthday: a cake with a candle.
  static const DanaviewIconData birthday = DanaviewIconData(IconData(0xE30E, fontFamily: _f));

  /// Gestures: a tap with its ripple.
  static const DanaviewIconData touch = DanaviewIconData(IconData(0xE30F, fontFamily: _f));

  /// Data usage: a pie chart.
  static const DanaviewIconData dataUsage = DanaviewIconData(IconData(0xE310, fontFamily: _f));

  /// Diagnostics and stats: a line chart.
  static const DanaviewIconData diagnostics = DanaviewIconData(IconData(0xE311, fontFamily: _f));

  /// Latency (ping): a stopwatch.
  static const DanaviewIconData latency = DanaviewIconData(IconData(0xE312, fontFamily: _f));

  /// Jitter: a wave.
  static const DanaviewIconData jitter = DanaviewIconData(IconData(0xE313, fontFamily: _f));

  /// Signal strength: rising bars.
  static const DanaviewIconData signal = DanaviewIconData(IconData(0xE314, fontFamily: _f));

  /// A redirect or a route: a path between two points.
  static const DanaviewIconData route = DanaviewIconData(IconData(0xE315, fontFamily: _f));

  /// Check a link: a checklist.
  static const DanaviewIconData checklist = DanaviewIconData(IconData(0xE316, fontFamily: _f));

  /// Media info: a screen with an i.
  static const DanaviewIconData mediaInfo = DanaviewIconData(IconData(0xE317, fontFamily: _f));

  /// Time (watch time): a clock.
  static const DanaviewIconData clock = DanaviewIconData(IconData(0xE318, fontFamily: _f));

  /// Standard-definition video: SD.
  static const DanaviewIconData qualitySd = DanaviewIconData(IconData(0xE319, fontFamily: _f));

  /// High-definition video: HD.
  static const DanaviewIconData qualityHd = DanaviewIconData(IconData(0xE31A, fontFamily: _f));

  /// Ultra-HD video: 4K.
  static const DanaviewIconData quality4k = DanaviewIconData(IconData(0xE31B, fontFamily: _f));

  /// High quality: HQ.
  static const DanaviewIconData qualityHigh = DanaviewIconData(IconData(0xE31C, fontFamily: _f));

  /// An on-device model (the speech-recognition model Auto captions download): a chip.
  static const DanaviewIconData model = DanaviewIconData(IconData(0xE31D, fontFamily: _f));

  /// A place (where a photo or video was taken): a map pin.
  static const DanaviewIconData location = DanaviewIconData(IconData(0xE31E, fontFamily: _f));

  /// A camera and its settings (the camera that took a photo): a camera body with a lens.
  static const DanaviewIconData camera = DanaviewIconData(IconData(0xE31F, fontFamily: _f));

  /// Every icon, in code-point order.
  static const List<DanaviewIconData> values = [
    video,
    videos,
    photo,
    photos,
    livePhoto,
    photoAdd,
    photoOff,
    file,
    document,
    text,
    pdf,
    word,
    excel,
    powerpoint,
    audio,
    folder,
    folderOpen,
    folderAdd,
    folderOff,
    move,
    home,
    playlist,
    playlistAdd,
    playlistRemove,
    queue,
    addToQueue,
    playNext,
    project,
    editor,
    library,
    link,
    web,
    stream,
    folderVideo,
    device,
    play,
    pause,
    stop,
    replay,
    skipNext,
    skipPrevious,
    seekForward,
    seekBack,
    shuffle,
    repeat,
    repeatOne,
    add,
    remove,
    close,
    clear,
    back,
    chevronRight,
    chevronLeft,
    chevronDown,
    chevronUp,
    more,
    share,
    delete,
    favourite,
    favouriteFilled,
    info,
    error,
    warning,
    checkCircle,
    removeCircle,
    check,
    rotateRight,
    rotateLeft,
    rotateUpsideDown,
    zoomIn,
    zoomOut,
    search,
    filter,
    filterOff,
    sort,
    sortOrder,
    settings,
    import,
    export,
    download,
    upload,
    edit,
    editPhoto,
    ai,
    sign,
    annotate,
    pen,
    highlighter,
    textTool,
    underline,
    strikethrough,
    eraser,
    select,
    merge,
    split,
    organise,
    grid,
    compress,
    copy,
    duplicate,
    paste,
    pasteOff,
    openExternal,
    undo,
    redo,
    refresh,
    reset,
    history,
    dragHandle,
    selectAll,
    deselect,
    contents,
    fitPage,
    preview,
    fileAdd,
    fileReplace,
    clean,
    eyedropper,
    playbackSpeed,
    subtitles,
    subtitlesOff,
    loopStart,
    loopEnd,
    frameBack,
    frameForward,
    lock,
    unlock,
    pip,
    airplay,
    brightnessLow,
    brightnessHigh,
    volumeMuted,
    volumeNone,
    volumeLow,
    volumeHigh,
    fullscreen,
    fullscreenExit,
    orientation,
    headphones,
    equalizer,
    colour,
    sleepTimer,
    keyboard,
    adjust,
    waveform,
    speedTest,
    storage,
    network,
    networkOff,
    cloudOff,
    profile,
    personRemove,
    privacy,
    help,
    licences,
    legal,
    mail,
    phone,
    calendar,
    birthday,
    touch,
    dataUsage,
    diagnostics,
    latency,
    jitter,
    signal,
    route,
    checklist,
    mediaInfo,
    clock,
    qualitySd,
    qualityHd,
    quality4k,
    qualityHigh,
    model,
    location,
    camera,
  ];

  /// The drawing of each icon, by code point.
  static const Map<int, DanaviewIconDrawing> drawings = {
    0xE000: DanaviewIconDrawing('video', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.fill('M10.5 9.3v5.4L15 12z'),
      DanaviewIconPath.stroke('M10.5 9.3v5.4L15 12z'),
    ]),
    0xE001: DanaviewIconDrawing('videos', [
      DanaviewIconPath.stroke('M5.5 4h13'),
      DanaviewIconPath.stroke('M5.5 7.5h13a2.5 2.5 0 0 1 2.5 2.5v8a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-8a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.fill('M10.6 11.4v5.2l4.3-2.6z'),
      DanaviewIconPath.stroke('M10.6 11.4v5.2l4.3-2.6z'),
    ]),
    0xE002: DanaviewIconDrawing('photo', [
      DanaviewIconPath.stroke('M6 4h12a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-12a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M3.5 15.5l4.1-4.1a1.5 1.5 0 0 1 2.1 0l8 8M13.4 15.1l1.7-1.7a1.5 1.5 0 0 1 2.1 0l3.3 3.3'),
      DanaviewIconPath.fill('M13.9 8.6a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
    ]),
    0xE003: DanaviewIconDrawing('photos', [
      DanaviewIconPath.stroke('M6.5 3.5h11.5a2.5 2.5 0 0 1 2.5 2.5v11'),
      DanaviewIconPath.stroke('M5.5 7h9.5a2.5 2.5 0 0 1 2.5 2.5v8.5a2.5 2.5 0 0 1 -2.5 2.5h-9.5a2.5 2.5 0 0 1 -2.5 -2.5v-8.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M3 17.3l3.6-3.6a1.4 1.4 0 0 1 2 0l5.4 5.4M11.5 16.2l1.2-1.2a1.4 1.4 0 0 1 2 0l2.8 2.8'),
      DanaviewIconPath.fill('M11.7 10.8a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0z'),
    ]),
    0xE004: DanaviewIconDrawing('livePhoto', [
      DanaviewIconPath.fill('M10.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
      DanaviewIconPath.stroke('M7 12a5 5 0 1 0 10 0a5 5 0 1 0 -10 0z'),
      DanaviewIconPath.fill('M11.05 3.2a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM15.45 4.38a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM18.67 7.6a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM19.85 12a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM18.67 16.4a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM15.45 19.62a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM11.05 20.8a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM6.65 19.62a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM3.43 16.4a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM2.25 12a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM3.43 7.6a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM6.65 4.38a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0z'),
    ]),
    0xE005: DanaviewIconDrawing('photoAdd', [
      DanaviewIconPath.stroke('M20 12.5V17a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3h5.5'),
      DanaviewIconPath.stroke('M4 16.5l3.8-3.8a1.5 1.5 0 0 1 2.1 0l6.2 6.2M14 15.8l.9-.9a1.5 1.5 0 0 1 2.1 0l3 3'),
      DanaviewIconPath.stroke('M18 2.5v6M15 5.5h6'),
    ]),
    0xE006: DanaviewIconDrawing('photoOff', [
      DanaviewIconPath.stroke('M6 4h12a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-12a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M3.5 15.5l4.1-4.1a1.5 1.5 0 0 1 2.1 0l8 8M13.4 15.1l1.7-1.7a1.5 1.5 0 0 1 2.1 0l3.3 3.3'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE007: DanaviewIconDrawing('file', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
    ]),
    0xE008: DanaviewIconDrawing('document', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M8.5 13h7M8.5 16.5h4.5'),
    ]),
    0xE009: DanaviewIconDrawing('text', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M8.5 11.5h7M12 11.5v7'),
    ]),
    0xE00A: DanaviewIconDrawing('pdf', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M10 18.5v-7h2.5a2.25 2.25 0 0 1 0 4.5H10'),
    ]),
    0xE00B: DanaviewIconDrawing('word', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M7.9 11.5l1.8 7 2.3-5 2.3 5 1.8-7'),
    ]),
    0xE00C: DanaviewIconDrawing('excel', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M8 11.5h8v7H8zM8 15h8M12 11.5v7'),
    ]),
    0xE00D: DanaviewIconDrawing('powerpoint', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M15 15.5a3.5 3.5 0 1 1-3.5-3.5v3.5z'),
      DanaviewIconPath.fill('M12.4 11.1a3.5 3.5 0 0 1 3.5 3.5h-3.5z'),
    ]),
    0xE00E: DanaviewIconDrawing('audio', [
      DanaviewIconPath.stroke('M9 17.5V6.2L19 4v11'),
      DanaviewIconPath.fill('M4.2 17.5a2.4 2.4 0 1 0 4.8 0a2.4 2.4 0 1 0 -4.8 0z'),
      DanaviewIconPath.fill('M14.2 15a2.4 2.4 0 1 0 4.8 0a2.4 2.4 0 1 0 -4.8 0z'),
    ]),
    0xE00F: DanaviewIconDrawing('folder', [
      DanaviewIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
    ]),
    0xE010: DanaviewIconDrawing('folderOpen', [
      DanaviewIconPath.stroke('M3 17.5v-10A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.2a2.5 2.5 0 0 1 2.5 2.5v1'),
      DanaviewIconPath.stroke('M3 17.5l2.2-5.2A2 2 0 0 1 7 11h13.3a1.2 1.2 0 0 1 1.1 1.7l-2.3 5.7a2.5 2.5 0 0 1-2.3 1.6H5.5A2.5 2.5 0 0 1 3 17.5z'),
    ]),
    0xE011: DanaviewIconDrawing('folderAdd', [
      DanaviewIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DanaviewIconPath.stroke('M12 10.7v6M9 13.7h6'),
    ]),
    0xE012: DanaviewIconDrawing('folderOff', [
      DanaviewIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE013: DanaviewIconDrawing('move', [
      DanaviewIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DanaviewIconPath.stroke('M8.5 13.7h7M12.6 10.8l2.9 2.9-2.9 2.9'),
    ]),
    0xE014: DanaviewIconDrawing('home', [
      DanaviewIconPath.stroke('M4 10.2 12 4l8 6.2v8.3a2 2 0 0 1-2 2h-3.5V15h-5v5.5H6a2 2 0 0 1-2-2z'),
    ]),
    0xE015: DanaviewIconDrawing('playlist', [
      DanaviewIconPath.stroke('M4 6h12M4 11h12M4 16h6.5'),
      DanaviewIconPath.stroke('M19 16.5V8l2.5 1'),
      DanaviewIconPath.fill('M14.8 16.6a2.1 2.1 0 1 0 4.2 0a2.1 2.1 0 1 0 -4.2 0z'),
    ]),
    0xE016: DanaviewIconDrawing('playlistAdd', [
      DanaviewIconPath.stroke('M4 6h12M4 11h12M4 16h6.5'),
      DanaviewIconPath.stroke('M17.5 13.5v7M14 17h7'),
    ]),
    0xE017: DanaviewIconDrawing('playlistRemove', [
      DanaviewIconPath.stroke('M4 6h12M4 11h12M4 16h6.5'),
      DanaviewIconPath.stroke('M14 16.5h7'),
    ]),
    0xE018: DanaviewIconDrawing('queue', [
      DanaviewIconPath.stroke('M4 6h13M4 11h13M4 16h6.5'),
      DanaviewIconPath.fill('M15 13.6v6.3l5-3.15z'),
      DanaviewIconPath.stroke('M15 13.6v6.3l5-3.15z'),
    ]),
    0xE019: DanaviewIconDrawing('addToQueue', [
      DanaviewIconPath.stroke('M5.5 4h13'),
      DanaviewIconPath.stroke('M5.5 7.5h13a2.5 2.5 0 0 1 2.5 2.5v8a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-8a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M12 11v6M9 14h6'),
    ]),
    0xE01A: DanaviewIconDrawing('playNext', [
      DanaviewIconPath.stroke('M5.5 4h13'),
      DanaviewIconPath.stroke('M5.5 7.5h13a2.5 2.5 0 0 1 2.5 2.5v8a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-8a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.fill('M10.6 11.4v5.2l4.3-2.6z'),
      DanaviewIconPath.stroke('M10.6 11.4v5.2l4.3-2.6z'),
    ]),
    0xE01B: DanaviewIconDrawing('project', [
      DanaviewIconPath.stroke('M3 10h18v8a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 18zM3 10V6.5A2.5 2.5 0 0 1 5.5 4h13A2.5 2.5 0 0 1 21 6.5V10'),
      DanaviewIconPath.stroke('M9.5 4 7 10M15.5 4 13 10'),
    ]),
    0xE01C: DanaviewIconDrawing('editor', [
      DanaviewIconPath.stroke('M13.5 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h4.5M13.5 3 18.5 8v2.5'),
      DanaviewIconPath.fill('M13.5 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.erase('M22.03 12.97L14.53 20.47', width: 6.2),
      DanaviewIconPath.fill('M21.32 10.99L24.01 13.68L17.22 20.47L14.53 17.78z'),
      DanaviewIconPath.fill('M14.25 18.07L16.93 20.75L13.4 21.6z'),
      DanaviewIconPath.fill('M22.45 9.86L25.14 12.55L24.43 13.26L21.74 10.57z'),
    ]),
    0xE01D: DanaviewIconDrawing('library', [
      DanaviewIconPath.stroke('M13.5 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h4.5M13.5 3 18.5 8v2.5'),
      DanaviewIconPath.fill('M13.5 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.erase('M13.4 13.4 21.4 17.6 13.4 21.8z', width: 3.2),
      DanaviewIconPath.fill('M13.4 13.4 21.4 17.6 13.4 21.8z'),
    ]),
    0xE01E: DanaviewIconDrawing('link', [
      DanaviewIconPath.stroke('M13.13 15.96L11.29 17.8A3.6 3.6 0 0 1 6.2 12.71L8.04 10.87M10.87 8.04L12.71 6.2A3.6 3.6 0 0 1 17.8 11.29L15.96 13.13M9.88 14.12L14.12 9.88'),
    ]),
    0xE01F: DanaviewIconDrawing('web', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M12 3a4 9 0 0 1 0 18 4 9 0 0 1 0-18zM3.5 12h17'),
    ]),
    0xE020: DanaviewIconDrawing('stream', [
      DanaviewIconPath.fill('M10 12a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
      DanaviewIconPath.stroke('M8.5 15.5a5 5 0 0 1 0-7M15.5 8.5a5 5 0 0 1 0 7M5.6 18.4a9 9 0 0 1 0-12.8M18.4 5.6a9 9 0 0 1 0 12.8'),
    ]),
    0xE021: DanaviewIconDrawing('folderVideo', [
      DanaviewIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DanaviewIconPath.fill('M10.3 11.2v5L14.5 13.7z'),
      DanaviewIconPath.stroke('M10.3 11.2v5L14.5 13.7z'),
    ]),
    0xE022: DanaviewIconDrawing('device', [
      DanaviewIconPath.stroke('M8.5 2.5h7a2.5 2.5 0 0 1 2.5 2.5v14a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 6 19v-14a2.5 2.5 0 0 1 2.5-2.5z'),
      DanaviewIconPath.stroke('M11 18.5h2'),
      DanaviewIconPath.fill('M10.6 8.8v4.4l3.6-2.2z'),
      DanaviewIconPath.stroke('M10.6 8.8v4.4l3.6-2.2z'),
    ]),
    0xE100: DanaviewIconDrawing('play', [
      DanaviewIconPath.fill('M8 5.6v12.8L18.4 12z'),
      DanaviewIconPath.stroke('M8 5.6v12.8L18.4 12z'),
    ]),
    0xE101: DanaviewIconDrawing('pause', [
      DanaviewIconPath.fill('M7.3 5h1.4a1.3 1.3 0 0 1 1.3 1.3v11.4a1.3 1.3 0 0 1 -1.3 1.3h-1.4a1.3 1.3 0 0 1 -1.3 -1.3v-11.4a1.3 1.3 0 0 1 1.3 -1.3z'),
      DanaviewIconPath.fill('M15.3 5h1.4a1.3 1.3 0 0 1 1.3 1.3v11.4a1.3 1.3 0 0 1 -1.3 1.3h-1.4a1.3 1.3 0 0 1 -1.3 -1.3v-11.4a1.3 1.3 0 0 1 1.3 -1.3z'),
    ]),
    0xE102: DanaviewIconDrawing('stop', [
      DanaviewIconPath.fill('M8 6h8a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-8a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2z'),
    ]),
    0xE103: DanaviewIconDrawing('replay', [
      DanaviewIconPath.stroke('M4.5 12a7.5 7.5 0 1 0 2.2-5.3L4.5 8.9'),
      DanaviewIconPath.stroke('M4.5 4.5v4.4h4.4'),
      DanaviewIconPath.fill('M10.6 9.9v4.2l3.5-2.1z'),
      DanaviewIconPath.stroke('M10.6 9.9v4.2l3.5-2.1z'),
    ]),
    0xE104: DanaviewIconDrawing('skipNext', [
      DanaviewIconPath.fill('M5.8 6.5v11L14.6 12z'),
      DanaviewIconPath.stroke('M5.8 6.5v11L14.6 12z'),
      DanaviewIconPath.stroke('M18.5 6v12'),
    ]),
    0xE105: DanaviewIconDrawing('skipPrevious', [
      DanaviewIconPath.fill('M18.2 6.5v11L9.4 12z'),
      DanaviewIconPath.stroke('M18.2 6.5v11L9.4 12z'),
      DanaviewIconPath.stroke('M5.5 6v12'),
    ]),
    0xE106: DanaviewIconDrawing('seekForward', [
      DanaviewIconPath.fill('M3.8 7.3v9.4l7.2-4.7z'),
      DanaviewIconPath.stroke('M3.8 7.3v9.4l7.2-4.7z'),
      DanaviewIconPath.fill('M12.8 7.3v9.4L20 12z'),
      DanaviewIconPath.stroke('M12.8 7.3v9.4L20 12z'),
    ]),
    0xE107: DanaviewIconDrawing('seekBack', [
      DanaviewIconPath.fill('M20.2 7.3v9.4L13 12z'),
      DanaviewIconPath.stroke('M20.2 7.3v9.4L13 12z'),
      DanaviewIconPath.fill('M11.2 7.3v9.4L4 12z'),
      DanaviewIconPath.stroke('M11.2 7.3v9.4L4 12z'),
    ]),
    0xE108: DanaviewIconDrawing('shuffle', [
      DanaviewIconPath.stroke('M3 17h2.6a4 4 0 0 0 3.3-1.8l5.7-8.4A4 4 0 0 1 17.9 5H21M3 7h2.6a4 4 0 0 1 3.3 1.8l.7 1M14.1 14.3l.5.9a4 4 0 0 0 3.3 1.8H21'),
      DanaviewIconPath.stroke('M18.5 2.5 21 5l-2.5 2.5M18.5 14.5 21 17l-2.5 2.5'),
    ]),
    0xE109: DanaviewIconDrawing('repeat', [
      DanaviewIconPath.stroke('M17 2.5 20 5.5l-3 3M4 11.5V10a4.5 4.5 0 0 1 4.5-4.5H20M7 21.5 4 18.5l3-3M20 12.5V14a4.5 4.5 0 0 1-4.5 4.5H4'),
    ]),
    0xE10A: DanaviewIconDrawing('repeatOne', [
      DanaviewIconPath.stroke('M17 2.5 20 5.5l-3 3M4 11.5V10a4.5 4.5 0 0 1 4.5-4.5H20M7 21.5 4 18.5l3-3M20 12.5V14a4.5 4.5 0 0 1-4.5 4.5H4'),
      DanaviewIconPath.stroke('M11 10.6l1.3-.9v4.6'),
    ]),
    0xE10B: DanaviewIconDrawing('add', [
      DanaviewIconPath.stroke('M12 5v14M5 12h14'),
    ]),
    0xE10C: DanaviewIconDrawing('remove', [
      DanaviewIconPath.stroke('M5 12h14'),
    ]),
    0xE10D: DanaviewIconDrawing('close', [
      DanaviewIconPath.stroke('M6.5 6.5l11 11M17.5 6.5l-11 11'),
    ]),
    0xE10E: DanaviewIconDrawing('clear', [
      DanaviewIconPath.fill('M2.5 12a9.5 9.5 0 1 0 19 0a9.5 9.5 0 1 0 -19 0z'),
      DanaviewIconPath.erase('M9 9l6 6M15 9l-6 6', width: 1.8),
    ]),
    0xE10F: DanaviewIconDrawing('back', [
      DanaviewIconPath.stroke('M15 4.5 7.5 12l7.5 7.5'),
    ]),
    0xE110: DanaviewIconDrawing('chevronRight', [
      DanaviewIconPath.stroke('M9.5 5.5 16 12l-6.5 6.5'),
    ]),
    0xE111: DanaviewIconDrawing('chevronLeft', [
      DanaviewIconPath.stroke('M14.5 5.5 8 12l6.5 6.5'),
    ]),
    0xE112: DanaviewIconDrawing('chevronDown', [
      DanaviewIconPath.stroke('M5.5 9 12 15.5 18.5 9'),
    ]),
    0xE113: DanaviewIconDrawing('chevronUp', [
      DanaviewIconPath.stroke('M5.5 15 12 8.5l6.5 6.5'),
    ]),
    0xE114: DanaviewIconDrawing('more', [
      DanaviewIconPath.fill('M3.7 12a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0 -3.6 0zM10.2 12a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0 -3.6 0zM16.7 12a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0 -3.6 0z'),
    ]),
    0xE115: DanaviewIconDrawing('share', [
      DanaviewIconPath.stroke('M8.5 10H7a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-7a2 2 0 0 0-2-2h-1.5'),
      DanaviewIconPath.stroke('M12 3v11.5M8.5 6.5 12 3l3.5 3.5'),
    ]),
    0xE116: DanaviewIconDrawing('delete', [
      DanaviewIconPath.stroke('M4 6.5h16M9 6.5V5a1.5 1.5 0 0 1 1.5-1.5h3A1.5 1.5 0 0 1 15 5v1.5M6 6.5l.9 12.2a2 2 0 0 0 2 1.8h6.2a2 2 0 0 0 2-1.8L18 6.5'),
      DanaviewIconPath.stroke('M10 10.5v6M14 10.5v6'),
    ]),
    0xE117: DanaviewIconDrawing('favourite', [
      DanaviewIconPath.stroke('M12 3.6L14.41 9.28L20.56 9.82L15.9 13.87L17.29 19.88L12 16.7L6.71 19.88L8.1 13.87L3.44 9.82L9.59 9.28z'),
    ]),
    0xE118: DanaviewIconDrawing('favouriteFilled', [
      DanaviewIconPath.fill('M12 3.6L14.41 9.28L20.56 9.82L15.9 13.87L17.29 19.88L12 16.7L6.71 19.88L8.1 13.87L3.44 9.82L9.59 9.28z'),
      DanaviewIconPath.stroke('M12 3.6L14.41 9.28L20.56 9.82L15.9 13.87L17.29 19.88L12 16.7L6.71 19.88L8.1 13.87L3.44 9.82L9.59 9.28z'),
    ]),
    0xE119: DanaviewIconDrawing('info', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M12 11v5.5'),
      DanaviewIconPath.fill('M10.85 7.7a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE11A: DanaviewIconDrawing('error', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M12 7.5V13'),
      DanaviewIconPath.fill('M10.85 16.4a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE11B: DanaviewIconDrawing('warning', [
      DanaviewIconPath.stroke('M10.27 4.5a2 2 0 0 1 3.46 0l7.5 13a2 2 0 0 1-1.73 3H4.5a2 2 0 0 1-1.73-3z'),
      DanaviewIconPath.stroke('M12 9.5v4'),
      DanaviewIconPath.fill('M10.9 16.9a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE11C: DanaviewIconDrawing('checkCircle', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M8 12.3l2.7 2.7L16 9.6'),
    ]),
    0xE11D: DanaviewIconDrawing('removeCircle', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M8 12h8'),
    ]),
    0xE11E: DanaviewIconDrawing('check', [
      DanaviewIconPath.stroke('M5 12.5l4.5 4.5L19 7.5'),
    ]),
    0xE11F: DanaviewIconDrawing('rotateRight', [
      DanaviewIconPath.stroke('M20.5 12a8.5 8.5 0 1 1-2.49-6.01L20.5 8.5'),
      DanaviewIconPath.stroke('M20.5 4v4.5H16'),
    ]),
    0xE120: DanaviewIconDrawing('rotateLeft', [
      DanaviewIconPath.stroke('M3.5 12a8.5 8.5 0 1 0 2.49-6.01L3.5 8.5'),
      DanaviewIconPath.stroke('M3.5 4v4.5H8'),
    ]),
    0xE121: DanaviewIconDrawing('rotateUpsideDown', [
      DanaviewIconPath.stroke('M5.5 6v6.5a6.5 6.5 0 0 0 13 0V5.5'),
      DanaviewIconPath.stroke('M15.5 8.5l3-3 3 3'),
    ]),
    0xE122: DanaviewIconDrawing('zoomIn', [
      DanaviewIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DanaviewIconPath.stroke('M15.3 15.3 20 20M10.5 8v5M8 10.5h5'),
    ]),
    0xE123: DanaviewIconDrawing('zoomOut', [
      DanaviewIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DanaviewIconPath.stroke('M15.3 15.3 20 20M8 10.5h5'),
    ]),
    0xE124: DanaviewIconDrawing('search', [
      DanaviewIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DanaviewIconPath.stroke('M15.3 15.3 20 20'),
    ]),
    0xE125: DanaviewIconDrawing('filter', [
      DanaviewIconPath.stroke('M4 7h9.5M17.5 7H20M4 17h2.5M10.5 17H20'),
      DanaviewIconPath.stroke('M13.5 7a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM6.5 17a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
    ]),
    0xE126: DanaviewIconDrawing('filterOff', [
      DanaviewIconPath.stroke('M4 7h9.5M17.5 7H20M4 17h2.5M10.5 17H20'),
      DanaviewIconPath.stroke('M13.5 7a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM6.5 17a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE127: DanaviewIconDrawing('sort', [
      DanaviewIconPath.stroke('M4 7h16M7 12h10M10 17h4'),
    ]),
    0xE128: DanaviewIconDrawing('sortOrder', [
      DanaviewIconPath.stroke('M8 19.5v-15M4.5 8 8 4.5 11.5 8M16 4.5v15M12.5 16l3.5 3.5 3.5-3.5'),
    ]),
    0xE129: DanaviewIconDrawing('settings', [
      DanaviewIconPath.stroke('M10.11 4.95L10.61 2.7A9.4 9.4 0 0 1 13.39 2.7L13.89 4.95A7.3 7.3 0 0 1 15.65 5.68L17.59 4.44A9.4 9.4 0 0 1 19.56 6.41L18.32 8.35A7.3 7.3 0 0 1 19.05 10.11L21.3 10.61A9.4 9.4 0 0 1 21.3 13.39L19.05 13.89A7.3 7.3 0 0 1 18.32 15.65L19.56 17.59A9.4 9.4 0 0 1 17.59 19.56L15.65 18.32A7.3 7.3 0 0 1 13.89 19.05L13.39 21.3A9.4 9.4 0 0 1 10.61 21.3L10.11 19.05A7.3 7.3 0 0 1 8.35 18.32L6.41 19.56A9.4 9.4 0 0 1 4.44 17.59L5.68 15.65A7.3 7.3 0 0 1 4.95 13.89L2.7 13.39A9.4 9.4 0 0 1 2.7 10.61L4.95 10.11A7.3 7.3 0 0 1 5.68 8.35L4.44 6.41A9.4 9.4 0 0 1 6.41 4.44L8.35 5.68A7.3 7.3 0 0 1 10.11 4.95z'),
      DanaviewIconPath.stroke('M9 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
    ]),
    0xE12A: DanaviewIconDrawing('import', [
      DanaviewIconPath.stroke('M3.5 13.5V18a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-4.5M3.5 13.5H8l1.5 2.5h5l1.5-2.5h4.5'),
      DanaviewIconPath.stroke('M12 3.5v8M8.7 8.2 12 11.5l3.3-3.3'),
    ]),
    0xE12B: DanaviewIconDrawing('export', [
      DanaviewIconPath.stroke('M3.5 13.5V18a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-4.5M3.5 13.5H8l1.5 2.5h5l1.5-2.5h4.5'),
      DanaviewIconPath.stroke('M12 11.5v-8M8.7 6.8 12 3.5l3.3 3.3'),
    ]),
    0xE12C: DanaviewIconDrawing('download', [
      DanaviewIconPath.stroke('M12 4v11M7 10.5l5 5 5-5M5 20h14'),
    ]),
    0xE12D: DanaviewIconDrawing('upload', [
      DanaviewIconPath.stroke('M12 15V4M7 8.5l5-5 5 5M5 20h14'),
    ]),
    0xE12E: DanaviewIconDrawing('edit', [
      DanaviewIconPath.stroke('M4.5 19.5h3.8L19 8.8a2.4 2.4 0 0 0 0-3.4l-.4-.4a2.4 2.4 0 0 0-3.4 0L4.5 15.7z'),
      DanaviewIconPath.stroke('M14 6.2l3.8 3.8'),
    ]),
    0xE12F: DanaviewIconDrawing('editPhoto', [
      DanaviewIconPath.stroke('M4 20l9.3-9.3M15 9l1.5-1.5'),
      DanaviewIconPath.fill('M17.6 1.8Q17.6 4.4 20.2 4.4Q17.6 4.4 17.6 7Q17.6 4.4 15 4.4Q17.6 4.4 17.6 1.8zM19.8 10.3Q19.8 12 21.5 12Q19.8 12 19.8 13.7Q19.8 12 18.1 12Q19.8 12 19.8 10.3zM10.6 2.5Q10.6 4.2 12.3 4.2Q10.6 4.2 10.6 5.9Q10.6 4.2 8.9 4.2Q10.6 4.2 10.6 2.5z'),
    ]),
    0xE130: DanaviewIconDrawing('ai', [
      DanaviewIconPath.fill('M10 6.7Q10 13.5 16.8 13.5Q10 13.5 10 20.3Q10 13.5 3.2 13.5Q10 13.5 10 6.7zM18 2.6Q18 5.8 21.2 5.8Q18 5.8 18 9Q18 5.8 14.8 5.8Q18 5.8 18 2.6zM18.6 15Q18.6 17.2 20.8 17.2Q18.6 17.2 18.6 19.4Q18.6 17.2 16.4 17.2Q18.6 17.2 18.6 15z'),
    ]),
    0xE131: DanaviewIconDrawing('sign', [
      DanaviewIconPath.stroke('M3 20.5h18'),
      DanaviewIconPath.stroke('M4.5 16.5c1.6-3.4 3.2-8.5 4.8-8.5 1.2 0-.2 7 1.3 7 1.3 0 2.2-3.7 3.3-3.7.9 0 .6 2.7 1.6 2.7s1.7-1.4 3.5-1.4'),
    ]),
    0xE132: DanaviewIconDrawing('annotate', [
      DanaviewIconPath.stroke('M4 6h12M4 10.5h8M4 15h4'),
      DanaviewIconPath.stroke('M11.5 20.5h2.4l6.4-6.4a1.7 1.7 0 0 0-2.4-2.4l-6.4 6.4z'),
    ]),
    0xE133: DanaviewIconDrawing('pen', [
      DanaviewIconPath.stroke('M12 3.5 6.5 10l2.5 7h6l2.5-7zM12 3.5v6.5'),
      DanaviewIconPath.fill('M10.7 11.3a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
      DanaviewIconPath.stroke('M9 20.5h6'),
    ]),
    0xE134: DanaviewIconDrawing('highlighter', [
      DanaviewIconPath.stroke('M17.1 2.18L20.78 5.27L13.45 14L9.78 10.92zM9.78 10.92L13.45 14L10.76 15.66L8.61 13.86z'),
      DanaviewIconPath.fill('M8.61 13.86L10.76 15.66L8.83 17.17L7.45 16.02z'),
      DanaviewIconPath.stroke('M3 20.5h9'),
    ]),
    0xE135: DanaviewIconDrawing('textTool', [
      DanaviewIconPath.stroke('M5 7V5h14v2M12 5v14M9.5 19h5'),
    ]),
    0xE136: DanaviewIconDrawing('underline', [
      DanaviewIconPath.stroke('M7 4v6.5a5 5 0 0 0 10 0V4M5 20.5h14'),
    ]),
    0xE137: DanaviewIconDrawing('strikethrough', [
      DanaviewIconPath.stroke('M16.6 7.4C16 5.6 14.2 4.5 12 4.5c-2.7 0-4.5 1.4-4.5 3.4 0 1.5.9 2.5 2.8 3.1M4 12h16M8 16.6c.5 1.8 2.3 2.9 4.4 2.9 2.7 0 4.6-1.4 4.6-3.5 0-.8-.3-1.5-.8-2'),
    ]),
    0xE138: DanaviewIconDrawing('eraser', [
      DanaviewIconPath.stroke('M10.7 20 4.5 13.8a1.8 1.8 0 0 1 0-2.6l7.2-7.2a1.8 1.8 0 0 1 2.6 0l5.2 5.2a1.8 1.8 0 0 1 0 2.6L13.2 18.1M8.4 7.4l8.2 8.2'),
      DanaviewIconPath.stroke('M8 20.5h12'),
    ]),
    0xE139: DanaviewIconDrawing('select', [
      DanaviewIconPath.stroke('M5.5 4.5l13 6-6 2-2 6zM12.5 12.5l6 6'),
    ]),
    0xE13A: DanaviewIconDrawing('merge', [
      DanaviewIconPath.stroke('M7 3.5v3.3a4 4 0 0 0 1.2 2.9l3.8 3.8v7M17 3.5v3.3a4 4 0 0 1-1.2 2.9l-2.2 2.2'),
      DanaviewIconPath.stroke('M8.5 17l3.5 3.5 3.5-3.5'),
    ]),
    0xE13B: DanaviewIconDrawing('split', [
      DanaviewIconPath.stroke('M12 20.5v-8.2L5.8 6.1M18.2 6.1l-4.5 4.5'),
      DanaviewIconPath.stroke('M5.5 10.5v-5h5M18.5 10.5v-5h-5'),
    ]),
    0xE13C: DanaviewIconDrawing('organise', [
      DanaviewIconPath.stroke('M5.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM15.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM5.5 13.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2z'),
      DanaviewIconPath.stroke('M17 13.5v7M13.5 17h7'),
    ]),
    0xE13D: DanaviewIconDrawing('grid', [
      DanaviewIconPath.stroke('M5.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM15.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM5.5 13.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM15.5 13.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2z'),
    ]),
    0xE13E: DanaviewIconDrawing('compress', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M8.5 14h7M9.5 9.8 12 11.6l2.5-1.8M9.5 18.2 12 16.4l2.5 1.8'),
    ]),
    0xE13F: DanaviewIconDrawing('copy', [
      DanaviewIconPath.stroke('M11 8.5h7a2.5 2.5 0 0 1 2.5 2.5v7a2.5 2.5 0 0 1 -2.5 2.5h-7a2.5 2.5 0 0 1 -2.5 -2.5v-7a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M15.5 8.5V6A2.5 2.5 0 0 0 13 3.5H6A2.5 2.5 0 0 0 3.5 6v7A2.5 2.5 0 0 0 6 15.5h2.5'),
    ]),
    0xE140: DanaviewIconDrawing('duplicate', [
      DanaviewIconPath.stroke('M11 8.5h7a2.5 2.5 0 0 1 2.5 2.5v7a2.5 2.5 0 0 1 -2.5 2.5h-7a2.5 2.5 0 0 1 -2.5 -2.5v-7a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M15.5 8.5V6A2.5 2.5 0 0 0 13 3.5H6A2.5 2.5 0 0 0 3.5 6v7A2.5 2.5 0 0 0 6 15.5h2.5'),
      DanaviewIconPath.stroke('M14.5 11.5v6M11.5 14.5h6'),
    ]),
    0xE141: DanaviewIconDrawing('paste', [
      DanaviewIconPath.stroke('M9 4.5H7a2 2 0 0 0-2 2V19a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V6.5a2 2 0 0 0-2-2h-2'),
      DanaviewIconPath.stroke('M9.5 3h5a1 1 0 0 1 1 1v1a1 1 0 0 1 -1 1h-5a1 1 0 0 1 -1 -1v-1a1 1 0 0 1 1 -1z'),
    ]),
    0xE142: DanaviewIconDrawing('pasteOff', [
      DanaviewIconPath.stroke('M9 4.5H7a2 2 0 0 0-2 2V19a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V6.5a2 2 0 0 0-2-2h-2'),
      DanaviewIconPath.stroke('M9.5 3h5a1 1 0 0 1 1 1v1a1 1 0 0 1 -1 1h-5a1 1 0 0 1 -1 -1v-1a1 1 0 0 1 1 -1z'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE143: DanaviewIconDrawing('openExternal', [
      DanaviewIconPath.stroke('M19 13.5V18a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h4.5'),
      DanaviewIconPath.stroke('M14 4h6v6M20 4l-8.5 8.5'),
    ]),
    0xE144: DanaviewIconDrawing('undo', [
      DanaviewIconPath.stroke('M9 14 4 9l5-5'),
      DanaviewIconPath.stroke('M4 9h10.5a5.5 5.5 0 0 1 0 11H11'),
    ]),
    0xE145: DanaviewIconDrawing('redo', [
      DanaviewIconPath.stroke('M15 14l5-5-5-5'),
      DanaviewIconPath.stroke('M20 9H9.5a5.5 5.5 0 0 0 0 11H13'),
    ]),
    0xE146: DanaviewIconDrawing('refresh', [
      DanaviewIconPath.stroke('M4 12a8 8 0 0 1 13.66-5.66L20 8.5'),
      DanaviewIconPath.stroke('M20 4v4.5h-4.5'),
      DanaviewIconPath.stroke('M20 12a8 8 0 0 1-13.66 5.66L4 15.5'),
      DanaviewIconPath.stroke('M4 20v-4.5h4.5'),
    ]),
    0xE147: DanaviewIconDrawing('reset', [
      DanaviewIconPath.stroke('M4 12a8 8 0 1 0 2.34-5.66L4 8.5'),
      DanaviewIconPath.stroke('M4 4v4.5h4.5'),
      DanaviewIconPath.fill('M10.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
    ]),
    0xE148: DanaviewIconDrawing('history', [
      DanaviewIconPath.stroke('M4 12a8 8 0 1 0 2.34-5.66L4 8.5'),
      DanaviewIconPath.stroke('M4 4v4.5h4.5'),
      DanaviewIconPath.stroke('M12 8v4.3l2.8 1.8'),
    ]),
    0xE149: DanaviewIconDrawing('dragHandle', [
      DanaviewIconPath.fill('M7.5 5.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM13.5 5.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM7.5 12a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM13.5 12a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM7.5 18.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM13.5 18.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0z'),
    ]),
    0xE14A: DanaviewIconDrawing('selectAll', [
      DanaviewIconPath.stroke('M7 3.5h10a3.5 3.5 0 0 1 3.5 3.5v10a3.5 3.5 0 0 1 -3.5 3.5h-10a3.5 3.5 0 0 1 -3.5 -3.5v-10a3.5 3.5 0 0 1 3.5 -3.5z'),
      DanaviewIconPath.stroke('M8 12.3l2.8 2.8L16 9.6'),
    ]),
    0xE14B: DanaviewIconDrawing('deselect', [
      DanaviewIconPath.stroke('M3.5 8V7a3.5 3.5 0 0 1 3.5-3.5h1M16 3.5h1A3.5 3.5 0 0 1 20.5 7v1M20.5 16v1a3.5 3.5 0 0 1-3.5 3.5h-1M8 20.5H7A3.5 3.5 0 0 1 3.5 17v-1M10.5 3.5h3M20.5 10.5v3M13.5 20.5h-3M3.5 13.5v-3'),
    ]),
    0xE14C: DanaviewIconDrawing('contents', [
      DanaviewIconPath.stroke('M9 6h11M9 12h11M9 18h11'),
      DanaviewIconPath.fill('M3.5 6a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0zM3.5 12a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0zM3.5 18a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
    ]),
    0xE14D: DanaviewIconDrawing('fitPage', [
      DanaviewIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5'),
      DanaviewIconPath.stroke('M9.5 8.5h5a1.5 1.5 0 0 1 1.5 1.5v4a1.5 1.5 0 0 1 -1.5 1.5h-5a1.5 1.5 0 0 1 -1.5 -1.5v-4a1.5 1.5 0 0 1 1.5 -1.5z'),
    ]),
    0xE14E: DanaviewIconDrawing('preview', [
      DanaviewIconPath.stroke('M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z'),
      DanaviewIconPath.stroke('M9 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
    ]),
    0xE14F: DanaviewIconDrawing('fileAdd', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M12 11.5v6M9 14.5h6'),
    ]),
    0xE150: DanaviewIconDrawing('fileReplace', [
      DanaviewIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DanaviewIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DanaviewIconPath.stroke('M8.5 12.8h7l-2-2M15.5 17h-7l2 2'),
    ]),
    0xE151: DanaviewIconDrawing('clean', [
      DanaviewIconPath.stroke('M17.25 2.91L12.75 10.7'),
      DanaviewIconPath.stroke('M9.81 9L15.69 12.4L12.25 21.96L3.25 16.76z'),
      DanaviewIconPath.stroke('M9.19 13.27L5.94 18.09M10.75 14.17L7.85 19.19M12.31 15.07L9.76 20.29'),
    ]),
    0xE152: DanaviewIconDrawing('eyedropper', [
      DanaviewIconPath.fill('M17.52 3.37L20.63 6.48L17.09 10.02L13.98 6.91z'),
      DanaviewIconPath.stroke('M17.52 3.37L20.63 6.48L17.09 10.02L13.98 6.91z'),
      DanaviewIconPath.stroke('M12.57 5.49L18.51 11.43'),
      DanaviewIconPath.stroke('M14.55 7.47L7.47 14.55L5.99 18.01L9.45 16.53L16.53 9.45'),
    ]),
    0xE200: DanaviewIconDrawing('playbackSpeed', [
      DanaviewIconPath.stroke('M6.34 17.66A8 8 0 1 1 17.66 17.66'),
      DanaviewIconPath.fill('M10.4 9.3v5.4l4.4-2.7z'),
      DanaviewIconPath.stroke('M10.4 9.3v5.4l4.4-2.7z'),
    ]),
    0xE201: DanaviewIconDrawing('subtitles', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M6.5 12.5h3M12.5 12.5h5M6.5 15.5h7M16.5 15.5h1'),
    ]),
    0xE202: DanaviewIconDrawing('subtitlesOff', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M6.5 12.5h3M12.5 12.5h5M6.5 15.5h7M16.5 15.5h1'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE203: DanaviewIconDrawing('loopStart', [
      DanaviewIconPath.stroke('M6 5v14'),
      DanaviewIconPath.stroke('M17.5 6.5 12 12l5.5 5.5'),
    ]),
    0xE204: DanaviewIconDrawing('loopEnd', [
      DanaviewIconPath.stroke('M18 5v14'),
      DanaviewIconPath.stroke('M6.5 6.5 12 12l-5.5 5.5'),
    ]),
    0xE205: DanaviewIconDrawing('frameBack', [
      DanaviewIconPath.stroke('M14.3 6.5h4.4a1.8 1.8 0 0 1 1.8 1.8v7.4a1.8 1.8 0 0 1 -1.8 1.8h-4.4a1.8 1.8 0 0 1 -1.8 -1.8v-7.4a1.8 1.8 0 0 1 1.8 -1.8z'),
      DanaviewIconPath.fill('M9.5 8.5v7L4.2 12z'),
      DanaviewIconPath.stroke('M9.5 8.5v7L4.2 12z'),
    ]),
    0xE206: DanaviewIconDrawing('frameForward', [
      DanaviewIconPath.stroke('M5.3 6.5h4.4a1.8 1.8 0 0 1 1.8 1.8v7.4a1.8 1.8 0 0 1 -1.8 1.8h-4.4a1.8 1.8 0 0 1 -1.8 -1.8v-7.4a1.8 1.8 0 0 1 1.8 -1.8z'),
      DanaviewIconPath.fill('M14.5 8.5v7l5.3-3.5z'),
      DanaviewIconPath.stroke('M14.5 8.5v7l5.3-3.5z'),
    ]),
    0xE207: DanaviewIconDrawing('lock', [
      DanaviewIconPath.stroke('M7 10.5h10a2.5 2.5 0 0 1 2.5 2.5v5.5a2.5 2.5 0 0 1 -2.5 2.5h-10a2.5 2.5 0 0 1 -2.5 -2.5v-5.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M8 10.5V7.5a4 4 0 0 1 8 0v3'),
      DanaviewIconPath.fill('M10.6 15.7a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE208: DanaviewIconDrawing('unlock', [
      DanaviewIconPath.stroke('M7 10.5h10a2.5 2.5 0 0 1 2.5 2.5v5.5a2.5 2.5 0 0 1 -2.5 2.5h-10a2.5 2.5 0 0 1 -2.5 -2.5v-5.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M8 10.5V7.5a4 4 0 0 1 7.75-1.4'),
      DanaviewIconPath.fill('M10.6 15.7a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE209: DanaviewIconDrawing('pip', [
      DanaviewIconPath.stroke('M5.5 4.5h13a3 3 0 0 1 3 3v9a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-9a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.fill('M13.3 11.5h4.4a1.3 1.3 0 0 1 1.3 1.3v2.9a1.3 1.3 0 0 1 -1.3 1.3h-4.4a1.3 1.3 0 0 1 -1.3 -1.3v-2.9a1.3 1.3 0 0 1 1.3 -1.3z'),
    ]),
    0xE20A: DanaviewIconDrawing('airplay', [
      DanaviewIconPath.stroke('M7 18H5.5a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3h13a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3H17'),
      DanaviewIconPath.fill('M12 14.2 15.8 19.5H8.2z'),
      DanaviewIconPath.stroke('M12 14.2 15.8 19.5H8.2z'),
    ]),
    0xE20B: DanaviewIconDrawing('brightnessLow', [
      DanaviewIconPath.stroke('M8.4 12a3.6 3.6 0 1 0 7.2 0a3.6 3.6 0 1 0 -7.2 0z'),
      DanaviewIconPath.fill('M18.25 12a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM16.11 17.16a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM10.95 19.3a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM5.79 17.16a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM3.65 12a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM5.79 6.84a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM10.95 4.7a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM16.11 6.84a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0z'),
    ]),
    0xE20C: DanaviewIconDrawing('brightnessHigh', [
      DanaviewIconPath.stroke('M8 12a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DanaviewIconPath.stroke('M19 12L21.2 12M16.95 16.95L18.51 18.51M12 19L12 21.2M7.05 16.95L5.49 18.51M5 12L2.8 12M7.05 7.05L5.49 5.49M12 5L12 2.8M16.95 7.05L18.51 5.49'),
    ]),
    0xE20D: DanaviewIconDrawing('volumeMuted', [
      DanaviewIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
      DanaviewIconPath.stroke('M16.5 9.5l5 5M21.5 9.5l-5 5'),
    ]),
    0xE20E: DanaviewIconDrawing('volumeNone', [
      DanaviewIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
    ]),
    0xE20F: DanaviewIconDrawing('volumeLow', [
      DanaviewIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
      DanaviewIconPath.stroke('M16 9a4.2 4.2 0 0 1 0 6'),
    ]),
    0xE210: DanaviewIconDrawing('volumeHigh', [
      DanaviewIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
      DanaviewIconPath.stroke('M16 9a4.2 4.2 0 0 1 0 6M18.8 6.2a8.2 8.2 0 0 1 0 11.6'),
    ]),
    0xE211: DanaviewIconDrawing('fullscreen', [
      DanaviewIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5'),
    ]),
    0xE212: DanaviewIconDrawing('fullscreenExit', [
      DanaviewIconPath.stroke('M8.5 4v2.5a2 2 0 0 1-2 2H4M20 8.5h-2.5a2 2 0 0 1-2-2V4M15.5 20v-2.5a2 2 0 0 1 2-2H20M4 15.5h2.5a2 2 0 0 1 2 2V20'),
    ]),
    0xE213: DanaviewIconDrawing('orientation', [
      DanaviewIconPath.stroke('M10.3 6h3.4a1.8 1.8 0 0 1 1.8 1.8v8.4a1.8 1.8 0 0 1 -1.8 1.8h-3.4a1.8 1.8 0 0 1 -1.8 -1.8v-8.4a1.8 1.8 0 0 1 1.8 -1.8z'),
      DanaviewIconPath.stroke('M3.06 9.44A9.3 9.3 0 0 1 9.13 3.16M7.67 5.31L9.13 3.16L6.68 2.27M20.94 14.56A9.3 9.3 0 0 1 14.87 20.84M16.33 18.69L14.87 20.84L17.32 21.73'),
    ]),
    0xE214: DanaviewIconDrawing('headphones', [
      DanaviewIconPath.stroke('M3.5 17v-4.5a8.5 8.5 0 0 1 17 0V17'),
      DanaviewIconPath.stroke('M3.5 14.5H6a2 2 0 0 1 2 2V19a2 2 0 0 1-2 2h-.5a2 2 0 0 1-2-2zM20.5 14.5H18a2 2 0 0 0-2 2V19a2 2 0 0 0 2 2h.5a2 2 0 0 0 2-2z'),
    ]),
    0xE215: DanaviewIconDrawing('equalizer', [
      DanaviewIconPath.stroke('M4 10v4M8 6.5v11M12 3.5v17M16 8v8M20 10.5v3'),
    ]),
    0xE216: DanaviewIconDrawing('colour', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.fill('M12 3a9 9 0 0 0 0 18z'),
    ]),
    0xE217: DanaviewIconDrawing('sleepTimer', [
      DanaviewIconPath.stroke('M20 14.5A8.5 8.5 0 1 1 9.5 4a6.8 6.8 0 0 0 10.5 10.5z'),
    ]),
    0xE218: DanaviewIconDrawing('keyboard', [
      DanaviewIconPath.stroke('M5 6h14a2.5 2.5 0 0 1 2.5 2.5v7a2.5 2.5 0 0 1 -2.5 2.5h-14a2.5 2.5 0 0 1 -2.5 -2.5v-7a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.fill('M5.5 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM8.83 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM12.17 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM15.5 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0z'),
      DanaviewIconPath.stroke('M8 14.3h8'),
    ]),
    0xE219: DanaviewIconDrawing('adjust', [
      DanaviewIconPath.stroke('M6 4v4M6 12v8M12 4v10M12 18v2M18 4v2M18 10v10'),
      DanaviewIconPath.stroke('M4 10a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM10 16a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM16 8a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
    ]),
    0xE21A: DanaviewIconDrawing('waveform', [
      DanaviewIconPath.stroke('M5 5h14a2.5 2.5 0 0 1 2.5 2.5v9a2.5 2.5 0 0 1 -2.5 2.5h-14a2.5 2.5 0 0 1 -2.5 -2.5v-9a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M7 11v2M9.7 9v6M12.4 10.2v3.6M15.1 8.5v7M17.4 11v2'),
    ]),
    0xE300: DanaviewIconDrawing('speedTest', [
      DanaviewIconPath.stroke('M4.3 18.5a8.5 8.5 0 1 1 15.4 0'),
      DanaviewIconPath.stroke('M12 14.9l3.6-4.4'),
      DanaviewIconPath.fill('M10.3 14.9a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
    ]),
    0xE301: DanaviewIconDrawing('storage', [
      DanaviewIconPath.stroke('M5.7 3.5h12.6a2.2 2.2 0 0 1 2.2 2.2v3.1a2.2 2.2 0 0 1 -2.2 2.2h-12.6a2.2 2.2 0 0 1 -2.2 -2.2v-3.1a2.2 2.2 0 0 1 2.2 -2.2zM5.7 13h12.6a2.2 2.2 0 0 1 2.2 2.2v3.1a2.2 2.2 0 0 1 -2.2 2.2h-12.6a2.2 2.2 0 0 1 -2.2 -2.2v-3.1a2.2 2.2 0 0 1 2.2 -2.2z'),
      DanaviewIconPath.fill('M6.4 7.25a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0zM6.4 16.75a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE302: DanaviewIconDrawing('network', [
      DanaviewIconPath.stroke('M2.5 9.3a13.5 13.5 0 0 1 19 0M5.5 12.6a9 9 0 0 1 13 0M8.6 15.8a4.6 4.6 0 0 1 6.8 0'),
      DanaviewIconPath.fill('M10.6 19.2a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE303: DanaviewIconDrawing('networkOff', [
      DanaviewIconPath.stroke('M2.5 9.3a13.5 13.5 0 0 1 19 0M5.5 12.6a9 9 0 0 1 13 0M8.6 15.8a4.6 4.6 0 0 1 6.8 0'),
      DanaviewIconPath.fill('M10.6 19.2a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE304: DanaviewIconDrawing('cloudOff', [
      DanaviewIconPath.stroke('M7 18.5a4.5 4.5 0 0 1-.4-9A6 6 0 0 1 18 10.8a3.9 3.9 0 0 1-.5 7.7z'),
      DanaviewIconPath.erase('M3.5 3.5l17 17'),
      DanaviewIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE305: DanaviewIconDrawing('profile', [
      DanaviewIconPath.stroke('M8 8a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DanaviewIconPath.stroke('M4.5 20.5a7.5 7.5 0 0 1 15 0'),
    ]),
    0xE306: DanaviewIconDrawing('personRemove', [
      DanaviewIconPath.stroke('M6.2 8a3.8 3.8 0 1 0 7.6 0a3.8 3.8 0 1 0 -7.6 0z'),
      DanaviewIconPath.stroke('M3 20.5a7 7 0 0 1 14 0'),
      DanaviewIconPath.stroke('M16.5 10h5'),
    ]),
    0xE307: DanaviewIconDrawing('privacy', [
      DanaviewIconPath.stroke('M12 3 4.5 5.8v5.7c0 4.5 3.1 8.2 7.5 9.5 4.4-1.3 7.5-5 7.5-9.5V5.8z'),
      DanaviewIconPath.stroke('M9 12.2l2.2 2.2 3.8-4'),
    ]),
    0xE308: DanaviewIconDrawing('help', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M9.5 9.4a2.6 2.6 0 0 1 5.1.8c0 1.7-2.6 2.1-2.6 3.7'),
      DanaviewIconPath.fill('M10.85 16.9a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE309: DanaviewIconDrawing('licences', [
      DanaviewIconPath.stroke('M11 17H6a2.5 2.5 0 0 1-2.5-2.5v-8A2.5 2.5 0 0 1 6 4h12a2.5 2.5 0 0 1 2.5 2.5v4'),
      DanaviewIconPath.stroke('M7 8h10M7 11.5h5'),
      DanaviewIconPath.stroke('M13.7 14.5a2.8 2.8 0 1 0 5.6 0a2.8 2.8 0 1 0 -5.6 0z'),
      DanaviewIconPath.stroke('M14.8 16.8v4.2l1.7-1 1.7 1v-4.2'),
    ]),
    0xE30A: DanaviewIconDrawing('legal', [
      DanaviewIconPath.stroke('M12 5v15M8 20h8M5 7.5h14'),
      DanaviewIconPath.stroke('M5 7.5 2.5 13.5a2.5 2.5 0 0 0 5 0zM19 7.5l-2.5 6a2.5 2.5 0 0 0 5 0z'),
      DanaviewIconPath.fill('M10.6 4.3a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE30B: DanaviewIconDrawing('mail', [
      DanaviewIconPath.stroke('M5.5 5h13a2.5 2.5 0 0 1 2.5 2.5v9a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-9a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M3.6 7.3 12 13.2l8.4-5.9'),
    ]),
    0xE30C: DanaviewIconDrawing('phone', [
      DanaviewIconPath.stroke('M8.5 3.8 6.6 3.5A2 2 0 0 0 4.5 5c-.6 3.8.9 7.6 3.7 10.5 2.8 2.9 6.6 4.4 10.4 3.9a2 2 0 0 0 1.6-2.1l-.3-1.9a1.5 1.5 0 0 0-1.1-1.2l-2.6-.7a1.5 1.5 0 0 0-1.5.5l-1.2 1.3a10.5 10.5 0 0 1-5.4-5.4l1.3-1.2a1.5 1.5 0 0 0 .5-1.5l-.7-2.6A1.5 1.5 0 0 0 8.5 3.8z'),
    ]),
    0xE30D: DanaviewIconDrawing('calendar', [
      DanaviewIconPath.stroke('M6 5h12a2.5 2.5 0 0 1 2.5 2.5v10.5a2.5 2.5 0 0 1 -2.5 2.5h-12a2.5 2.5 0 0 1 -2.5 -2.5v-10.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DanaviewIconPath.stroke('M3.5 10h17M8 3v4M16 3v4'),
      DanaviewIconPath.fill('M7 14a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM11 14a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM15 14a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM7 17.2a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM11 17.2a1 1 0 1 0 2 0a1 1 0 1 0 -2 0z'),
    ]),
    0xE30E: DanaviewIconDrawing('birthday', [
      DanaviewIconPath.stroke('M3.5 20.5h17M5.5 20.5v-7a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v7'),
      DanaviewIconPath.stroke('M5.5 15.6c1.1 0 1.6-1 2.8-1s1.6 1 2.8 1 1.6-1 2.8-1 1.6 1 2.8 1 1.2-.5 1.8-.8M12 11.5V8.8'),
      DanaviewIconPath.fill('M12 3.5c1 1.2 1.4 2 1.4 2.7a1.4 1.4 0 0 1-2.8 0c0-.7.4-1.5 1.4-2.7z'),
    ]),
    0xE30F: DanaviewIconDrawing('touch', [
      DanaviewIconPath.fill('M9.4 12a2.6 2.6 0 1 0 5.2 0a2.6 2.6 0 1 0 -5.2 0z'),
      DanaviewIconPath.stroke('M6 12a6 6 0 1 0 12 0a6 6 0 1 0 -12 0z'),
      DanaviewIconPath.stroke('M5 5.8A9.5 9.5 0 0 1 19 5.8M5 18.2a9.5 9.5 0 0 0 14 0'),
    ]),
    0xE310: DanaviewIconDrawing('dataUsage', [
      DanaviewIconPath.stroke('M3.5 12a8.5 8.5 0 1 0 17 0a8.5 8.5 0 1 0 -17 0z'),
      DanaviewIconPath.fill('M12 12V3.5a8.5 8.5 0 0 1 8.5 8.5z'),
    ]),
    0xE311: DanaviewIconDrawing('diagnostics', [
      DanaviewIconPath.stroke('M4 4v14.5A1.5 1.5 0 0 0 5.5 20H20'),
      DanaviewIconPath.stroke('M8 15l3.5-4.5 3 3L19.5 7'),
    ]),
    0xE312: DanaviewIconDrawing('latency', [
      DanaviewIconPath.stroke('M4.5 13.5a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0 -15 0z'),
      DanaviewIconPath.stroke('M12 13.5V10M10 2.5h4M12 2.5V6M18.2 7.3l1.3-1.3'),
    ]),
    0xE313: DanaviewIconDrawing('jitter', [
      DanaviewIconPath.stroke('M3 12c1.5-3.6 3-3.6 4.5 0s3 3.6 4.5 0 3-3.6 4.5 0 3 3.6 4.5 0'),
    ]),
    0xE314: DanaviewIconDrawing('signal', [
      DanaviewIconPath.stroke('M5 19v-2.5M9.7 19v-6M14.3 19V9.5M19 19V5'),
    ]),
    0xE315: DanaviewIconDrawing('route', [
      DanaviewIconPath.stroke('M3.8 18a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0zM15.8 6a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0z'),
      DanaviewIconPath.stroke('M8.2 18H15a3 3 0 0 0 0-6H9a3 3 0 0 1 0-6h6.8'),
    ]),
    0xE316: DanaviewIconDrawing('checklist', [
      DanaviewIconPath.stroke('M4 7l1.8 1.8L9.2 5.5M4 15l1.8 1.8 3.4-3.3'),
      DanaviewIconPath.stroke('M12.5 7.2H20M12.5 15.2H20'),
    ]),
    0xE317: DanaviewIconDrawing('mediaInfo', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M12 11.3v4.2'),
      DanaviewIconPath.fill('M10.9 8.7a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE318: DanaviewIconDrawing('clock', [
      DanaviewIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DanaviewIconPath.stroke('M12 7v5l3.2 2'),
    ]),
    0xE319: DanaviewIconDrawing('qualitySd', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M10.2 9.9C9.9 9.3 9.2 9 8.3 9 7.2 9 6.5 9.6 6.5 10.5c0 1.9 3.8 1.1 3.8 3 0 .9-.8 1.5-1.9 1.5-.9 0-1.6-.4-2-1'),
      DanaviewIconPath.stroke('M13.3 9v6h1.4a3 3 0 0 0 0-6z'),
    ]),
    0xE31A: DanaviewIconDrawing('qualityHd', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M6.5 9v6M10 9v6M6.5 12H10'),
      DanaviewIconPath.stroke('M13.3 9v6h1.4a3 3 0 0 0 0-6z'),
    ]),
    0xE31B: DanaviewIconDrawing('quality4k', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M9.8 15V9L6 13.3h4.8'),
      DanaviewIconPath.stroke('M13.5 9v6M17.6 9l-4.1 3.5M15.3 11l2.5 4'),
    ]),
    0xE31C: DanaviewIconDrawing('qualityHigh', [
      DanaviewIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M6 9v6M9.5 9v6M6 12h3.5'),
      DanaviewIconPath.stroke('M12.5 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
      DanaviewIconPath.stroke('M16.6 14l1.8 1.8'),
    ]),
    0xE31D: DanaviewIconDrawing('model', [
      DanaviewIconPath.stroke('M8 6h8a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-8a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2z'),
      DanaviewIconPath.stroke('M10 2.8v3.2M14 2.8v3.2M10 18v3.2M14 18v3.2M2.8 10h3.2M2.8 14h3.2M18 10h3.2M18 14h3.2'),
      DanaviewIconPath.fill('M10 10h4v4h-4z'),
    ]),
    0xE31E: DanaviewIconDrawing('location', [
      DanaviewIconPath.stroke('M12 21c-3.6-3.9-6.5-7.4-6.5-11a6.5 6.5 0 0 1 13 0c0 3.6-2.9 7.1-6.5 11z'),
      DanaviewIconPath.fill('M9.8 10a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0z'),
    ]),
    0xE31F: DanaviewIconDrawing('camera', [
      DanaviewIconPath.stroke('M5.5 7h2.3l1.5-2.2h5.4L16.2 7h2.3a3 3 0 0 1 3 3v7a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-7a3 3 0 0 1 3 -3z'),
      DanaviewIconPath.stroke('M8.6 13.4a3.4 3.4 0 1 0 6.8 0a3.4 3.4 0 1 0 -6.8 0z'),
      DanaviewIconPath.fill('M17.4 9.9a0.9 0.9 0 1 0 1.8 0a0.9 0.9 0 1 0 -1.8 0z'),
    ]),
  };
}
