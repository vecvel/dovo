// Dovo's own icons, drawn on a 24-unit grid with a 1.8-unit rounded stroke and filled
// accents, in the language of the tab glyphs (DovoTabGlyph).
//
// Each icon is SVG path data: these strings are the source, and
// `scripts/icons/export_svgs.sh` writes them to `assets/icons/svg/<name>.svg` (a test fails when
// the two differ). Add an icon by giving it the next code point of its group, a constant
// below and its drawing in [DovoIcons.drawings]; then run the script.
import 'package:flutter/widgets.dart';

import 'dovo_icon_data.dart';

const _f = dovoIconFontFamily;

/// Dovo's own icons. Use them anywhere an [IconData] goes, and draw them with
/// [DovoIcon] (the kit's components already do). Each meaning has one icon: pick by
/// meaning (the docs say what each one is for), not by looks.
abstract final class DovoIcons {
  // Media and file types.

  /// A video: a screen with a play mark.
  static const DovoIconData video = DovoIconData(IconData(0xE000, fontFamily: _f));

  /// Videos as a collection (a tab, a filter, a video playlist): stacked screens.
  static const DovoIconData videos = DovoIconData(IconData(0xE001, fontFamily: _f));

  /// A photo: a frame with a hill and the sun.
  static const DovoIconData photo = DovoIconData(IconData(0xE002, fontFamily: _f));

  /// Photos as a collection (the Photos tab, an album, the photo library): a photo with the outer
  /// edges of a tilted one behind it.
  static const DovoIconData photos = DovoIconData(IconData(0xE003, fontFamily: _f));

  /// A Live Photo: a dot in a ring inside a dotted ring.
  static const DovoIconData livePhoto = DovoIconData(IconData(0xE004, fontFamily: _f));

  /// Saving as a photo: a frame with a plus at its corner.
  static const DovoIconData photoAdd = DovoIconData(IconData(0xE005, fontFamily: _f));

  /// A photo that can't be shown: a slashed frame.
  static const DovoIconData photoOff = DovoIconData(IconData(0xE006, fontFamily: _f));

  /// Any file: a page with a folded corner.
  static const DovoIconData file = DovoIconData(IconData(0xE007, fontFamily: _f));

  /// A document, and documents as a kind (the Documents tab, a filter): a page with lines.
  static const DovoIconData document = DovoIconData(IconData(0xE008, fontFamily: _f));

  /// A plain-text file: a page with a T.
  static const DovoIconData text = DovoIconData(IconData(0xE009, fontFamily: _f));

  /// A PDF: a page with a P.
  static const DovoIconData pdf = DovoIconData(IconData(0xE00A, fontFamily: _f));

  /// A word-processor document: a page with a W.
  static const DovoIconData word = DovoIconData(IconData(0xE00B, fontFamily: _f));

  /// A spreadsheet or a delimited table (CSV): a page with a grid.
  static const DovoIconData excel = DovoIconData(IconData(0xE00C, fontFamily: _f));

  /// A presentation: a page with a pie chart.
  static const DovoIconData powerpoint = DovoIconData(IconData(0xE00D, fontFamily: _f));

  /// Audio, an audio file or an audio track: a pair of notes.
  static const DovoIconData audio = DovoIconData(IconData(0xE00E, fontFamily: _f));

  /// A folder.
  static const DovoIconData folder = DovoIconData(IconData(0xE00F, fontFamily: _f));

  /// An open folder: open and browse a folder, or pick files.
  static const DovoIconData folderOpen = DovoIconData(IconData(0xE010, fontFamily: _f));

  /// A new folder: a folder with a plus.
  static const DovoIconData folderAdd = DovoIconData(IconData(0xE011, fontFamily: _f));

  /// A folder that is missing or can't be opened: a slashed folder.
  static const DovoIconData folderOff = DovoIconData(IconData(0xE012, fontFamily: _f));

  /// Move to a folder: a folder with an arrow.
  static const DovoIconData move = DovoIconData(IconData(0xE013, fontFamily: _f));

  /// A video playlist: a play mark with the list beside and below it (the queue's lines lead
  /// with the list and end with the play mark).
  static const DovoIconData videoPlaylist = DovoIconData(IconData(0xE015, fontFamily: _f));

  /// Add to a video playlist, or a new video playlist: lines with a plus.
  static const DovoIconData videoPlaylistAdd = DovoIconData(IconData(0xE016, fontFamily: _f));

  /// Remove from a video playlist: lines with a minus.
  static const DovoIconData videoPlaylistRemove = DovoIconData(IconData(0xE017, fontFamily: _f));

  /// The play queue (Up next): lines with a play mark.
  static const DovoIconData queue = DovoIconData(IconData(0xE018, fontFamily: _f));

  /// Add to the end of the queue: a stacked screen with a plus.
  static const DovoIconData addToQueue = DovoIconData(IconData(0xE019, fontFamily: _f));

  /// Play next: a stacked screen with a play mark.
  static const DovoIconData playNext = DovoIconData(IconData(0xE01A, fontFamily: _f));

  /// An editor project: a clapperboard.
  static const DovoIconData project = DovoIconData(IconData(0xE01B, fontFamily: _f));

  /// The library: two squares beside a tall tile, as the Library tab draws it (owner 2026-12-03).
  static const DovoIconData library = DovoIconData(IconData(0xE01D, fontFamily: _f));

  /// A link (URL): two chain links.
  static const DovoIconData link = DovoIconData(IconData(0xE01E, fontFamily: _f));

  /// The internet, a web address or a server: a globe.
  static const DovoIconData web = DovoIconData(IconData(0xE01F, fontFamily: _f));

  /// A live stream or a non-web link: a broadcast mark.
  static const DovoIconData stream = DovoIconData(IconData(0xE020, fontFamily: _f));

  /// A library folder of videos (a folder added to the library, the Folders root): a folder with
  /// a play mark.
  static const DovoIconData folderVideo = DovoIconData(IconData(0xE021, fontFamily: _f));

  /// The app's own video storage on this device ("On This Device"): a phone with a play mark on
  /// its screen.
  static const DovoIconData device = DovoIconData(IconData(0xE022, fontFamily: _f));

  // Actions.

  /// Play.
  static const DovoIconData play = DovoIconData(IconData(0xE100, fontFamily: _f));

  /// Pause.
  static const DovoIconData pause = DovoIconData(IconData(0xE101, fontFamily: _f));

  /// Stop.
  static const DovoIconData stop = DovoIconData(IconData(0xE102, fontFamily: _f));

  /// Play again from the start: a circling arrow round a play mark.
  static const DovoIconData replay = DovoIconData(IconData(0xE103, fontFamily: _f));

  /// Skip to the next item.
  static const DovoIconData skipNext = DovoIconData(IconData(0xE104, fontFamily: _f));

  /// Skip to the previous item.
  static const DovoIconData skipPrevious = DovoIconData(IconData(0xE105, fontFamily: _f));

  /// Skip forward in time.
  static const DovoIconData seekForward = DovoIconData(IconData(0xE106, fontFamily: _f));

  /// Skip back in time.
  static const DovoIconData seekBack = DovoIconData(IconData(0xE107, fontFamily: _f));

  /// Shuffle.
  static const DovoIconData shuffle = DovoIconData(IconData(0xE108, fontFamily: _f));

  /// Repeat all.
  static const DovoIconData repeat = DovoIconData(IconData(0xE109, fontFamily: _f));

  /// Repeat one.
  static const DovoIconData repeatOne = DovoIconData(IconData(0xE10A, fontFamily: _f));

  /// Add or new.
  static const DovoIconData add = DovoIconData(IconData(0xE10B, fontFamily: _f));

  /// Remove or decrease: a minus.
  static const DovoIconData remove = DovoIconData(IconData(0xE10C, fontFamily: _f));

  /// Close or cancel.
  static const DovoIconData close = DovoIconData(IconData(0xE10D, fontFamily: _f));

  /// Clear a field or a value: a filled circle with an x cut out.
  static const DovoIconData clear = DovoIconData(IconData(0xE10E, fontFamily: _f));

  /// Back (mirrored in right-to-left text).
  static const DovoIconData back = DovoIconData(IconData(0xE10F, fontFamily: _f, matchTextDirection: true));

  /// Opens a page or goes forward (mirrored in right-to-left text).
  static const DovoIconData chevronRight = DovoIconData(IconData(0xE110, fontFamily: _f, matchTextDirection: true));

  /// Goes backward (mirrored in right-to-left text).
  static const DovoIconData chevronLeft = DovoIconData(IconData(0xE111, fontFamily: _f, matchTextDirection: true));

  /// Expands, or opens a menu below.
  static const DovoIconData chevronDown = DovoIconData(IconData(0xE112, fontFamily: _f));

  /// Collapses.
  static const DovoIconData chevronUp = DovoIconData(IconData(0xE113, fontFamily: _f));

  /// More actions.
  static const DovoIconData more = DovoIconData(IconData(0xE114, fontFamily: _f));

  /// Share: a box with an arrow up.
  static const DovoIconData share = DovoIconData(IconData(0xE115, fontFamily: _f));

  /// Delete: a bin.
  static const DovoIconData delete = DovoIconData(IconData(0xE116, fontFamily: _f));

  /// Add to Favourites: a star.
  static const DovoIconData favourite = DovoIconData(IconData(0xE117, fontFamily: _f));

  /// In Favourites: a filled star.
  static const DovoIconData favouriteFilled = DovoIconData(IconData(0xE118, fontFamily: _f));

  /// Information, details or About: an i in a circle.
  static const DovoIconData info = DovoIconData(IconData(0xE119, fontFamily: _f));

  /// An error: an exclamation mark in a circle.
  static const DovoIconData error = DovoIconData(IconData(0xE11A, fontFamily: _f));

  /// A warning: an exclamation mark in a triangle.
  static const DovoIconData warning = DovoIconData(IconData(0xE11B, fontFamily: _f));

  /// Done or succeeded: a check in a circle.
  static const DovoIconData checkCircle = DovoIconData(IconData(0xE11C, fontFamily: _f));

  /// Skipped, or remove from a list: a minus in a circle.
  static const DovoIconData removeCircle = DovoIconData(IconData(0xE11D, fontFamily: _f));

  /// Confirm, save or selected: a check mark.
  static const DovoIconData check = DovoIconData(IconData(0xE11E, fontFamily: _f));

  /// Rotate clockwise.
  static const DovoIconData rotateRight = DovoIconData(IconData(0xE11F, fontFamily: _f));

  /// Rotate anticlockwise.
  static const DovoIconData rotateLeft = DovoIconData(IconData(0xE120, fontFamily: _f));

  /// Turn upside down (rotate 180 degrees): a U-turn arrow.
  static const DovoIconData rotateUpsideDown = DovoIconData(IconData(0xE121, fontFamily: _f));

  /// Zoom in.
  static const DovoIconData zoomIn = DovoIconData(IconData(0xE122, fontFamily: _f));

  /// Zoom out.
  static const DovoIconData zoomOut = DovoIconData(IconData(0xE123, fontFamily: _f));

  /// Search.
  static const DovoIconData search = DovoIconData(IconData(0xE124, fontFamily: _f));

  /// Filter and sort: sliders.
  static const DovoIconData filter = DovoIconData(IconData(0xE125, fontFamily: _f));

  /// No results for the filters: slashed sliders.
  static const DovoIconData filterOff = DovoIconData(IconData(0xE126, fontFamily: _f));

  /// Sort: lines of falling length.
  static const DovoIconData sort = DovoIconData(IconData(0xE127, fontFamily: _f));

  /// Settings: a gear.
  static const DovoIconData settings = DovoIconData(IconData(0xE129, fontFamily: _f));

  /// Import into Dovo: an arrow down into a tray.
  static const DovoIconData import = DovoIconData(IconData(0xE12A, fontFamily: _f));

  /// Save out of Dovo: an arrow up out of a tray.
  static const DovoIconData export = DovoIconData(IconData(0xE12B, fontFamily: _f));

  /// Download.
  static const DovoIconData download = DovoIconData(IconData(0xE12C, fontFamily: _f));

  /// Upload.
  static const DovoIconData upload = DovoIconData(IconData(0xE12D, fontFamily: _f));

  /// Edit or rename: a pencil.
  static const DovoIconData edit = DovoIconData(IconData(0xE12E, fontFamily: _f));

  /// Edit a photo: a wand with sparkles.
  static const DovoIconData editPhoto = DovoIconData(IconData(0xE12F, fontFamily: _f));

  /// The video editor and editing a video (Edit video, Settings › Video editor, its caches): a
  /// screen with a play mark and a pencil.
  static const DovoIconData editVideo = DovoIconData(IconData(0xE153, fontFamily: _f));

  /// AI features: sparkles.
  static const DovoIconData ai = DovoIconData(IconData(0xE130, fontFamily: _f));

  /// Sign: a signature on a line.
  static const DovoIconData sign = DovoIconData(IconData(0xE131, fontFamily: _f));

  /// Annotate: lines with a pencil.
  static const DovoIconData annotate = DovoIconData(IconData(0xE132, fontFamily: _f));

  /// The pen tool: a pen nib.
  static const DovoIconData pen = DovoIconData(IconData(0xE133, fontFamily: _f));

  /// The highlighter: a marker over a line.
  static const DovoIconData highlighter = DovoIconData(IconData(0xE134, fontFamily: _f));

  /// The text tool: a T.
  static const DovoIconData textTool = DovoIconData(IconData(0xE135, fontFamily: _f));

  /// Underline.
  static const DovoIconData underline = DovoIconData(IconData(0xE136, fontFamily: _f));

  /// Strike through.
  static const DovoIconData strikethrough = DovoIconData(IconData(0xE137, fontFamily: _f));

  /// The eraser.
  static const DovoIconData eraser = DovoIconData(IconData(0xE138, fontFamily: _f));

  /// The select tool: a pointer.
  static const DovoIconData select = DovoIconData(IconData(0xE139, fontFamily: _f));

  /// Merge: two lines joining into one.
  static const DovoIconData merge = DovoIconData(IconData(0xE13A, fontFamily: _f));

  /// Split: one line parting into two.
  static const DovoIconData split = DovoIconData(IconData(0xE13B, fontFamily: _f));

  /// Organise pages: tiles with a plus.
  static const DovoIconData organise = DovoIconData(IconData(0xE13C, fontFamily: _f));

  /// A grid of tiles: pages as thumbnails, or everything (the All filter).
  static const DovoIconData grid = DovoIconData(IconData(0xE13D, fontFamily: _f));

  /// Compress a file (make it smaller): a page with two corner arrows pointing into its middle.
  static const DovoIconData compress = DovoIconData(IconData(0xE13E, fontFamily: _f));

  /// Copy (to the clipboard or to another folder): two pages with folded corners, the second one
  /// behind the first, up and to the right.
  static const DovoIconData copy = DovoIconData(IconData(0xE13F, fontFamily: _f));

  /// Duplicate or extract a copy: two sheets with a plus.
  static const DovoIconData duplicate = DovoIconData(IconData(0xE140, fontFamily: _f));

  /// Paste: a clipboard.
  static const DovoIconData paste = DovoIconData(IconData(0xE141, fontFamily: _f));

  /// Open in another app: a box with an arrow out.
  static const DovoIconData openExternal = DovoIconData(IconData(0xE143, fontFamily: _f));

  /// Undo.
  static const DovoIconData undo = DovoIconData(IconData(0xE144, fontFamily: _f));

  /// Redo.
  static const DovoIconData redo = DovoIconData(IconData(0xE145, fontFamily: _f));

  /// Refresh, sync or try again: one clockwise loop, open at the lower left, led by a solid
  /// arrowhead.
  static const DovoIconData refresh = DovoIconData(IconData(0xE146, fontFamily: _f));

  /// Reset or undo all changes: a circling arrow round a dot.
  static const DovoIconData reset = DovoIconData(IconData(0xE147, fontFamily: _f));

  /// History or recently played: a clock with a circling arrow.
  static const DovoIconData history = DovoIconData(IconData(0xE148, fontFamily: _f));

  /// Drag to reorder: two columns of dots.
  static const DovoIconData dragHandle = DovoIconData(IconData(0xE149, fontFamily: _f));

  /// Select all: a checked box.
  static const DovoIconData selectAll = DovoIconData(IconData(0xE14A, fontFamily: _f));

  /// Select none: a dashed box.
  static const DovoIconData deselect = DovoIconData(IconData(0xE14B, fontFamily: _f));

  /// Contents or an outline: a bulleted list.
  static const DovoIconData contents = DovoIconData(IconData(0xE14C, fontFamily: _f));

  /// Fit to the screen: a page between corners.
  static const DovoIconData fitPage = DovoIconData(IconData(0xE14D, fontFamily: _f));

  /// Preview or show: an eye.
  static const DovoIconData preview = DovoIconData(IconData(0xE14E, fontFamily: _f));

  /// Save as a new file, or load a file: a page with a plus.
  static const DovoIconData fileAdd = DovoIconData(IconData(0xE14F, fontFamily: _f));

  /// Replace a file: a page with swap arrows.
  static const DovoIconData fileReplace = DovoIconData(IconData(0xE150, fontFamily: _f));

  /// Clean up or clear stored data: a broom.
  static const DovoIconData clean = DovoIconData(IconData(0xE151, fontFamily: _f));

  /// Pick a colour from the screen: an eyedropper.
  static const DovoIconData eyedropper = DovoIconData(IconData(0xE152, fontFamily: _f));

  // Player.

  /// Playback speed: a dial round a play mark.
  static const DovoIconData playbackSpeed = DovoIconData(IconData(0xE200, fontFamily: _f));

  /// Subtitles.
  static const DovoIconData subtitles = DovoIconData(IconData(0xE201, fontFamily: _f));

  /// Subtitles off.
  static const DovoIconData subtitlesOff = DovoIconData(IconData(0xE202, fontFamily: _f));

  /// Step back one frame.
  static const DovoIconData frameBack = DovoIconData(IconData(0xE205, fontFamily: _f));

  /// Step forward one frame.
  static const DovoIconData frameForward = DovoIconData(IconData(0xE206, fontFamily: _f));

  /// Lock (controls, a protected PDF).
  static const DovoIconData lock = DovoIconData(IconData(0xE207, fontFamily: _f));

  /// Unlock.
  static const DovoIconData unlock = DovoIconData(IconData(0xE208, fontFamily: _f));

  /// Picture in picture.
  static const DovoIconData pip = DovoIconData(IconData(0xE209, fontFamily: _f));

  /// AirPlay: a screen with a triangle.
  static const DovoIconData airplay = DovoIconData(IconData(0xE20A, fontFamily: _f));

  /// Low brightness: a small sun.
  static const DovoIconData brightnessLow = DovoIconData(IconData(0xE20B, fontFamily: _f));

  /// High brightness: a sun.
  static const DovoIconData brightnessHigh = DovoIconData(IconData(0xE20C, fontFamily: _f));

  /// Muted: a speaker with an x.
  static const DovoIconData volumeMuted = DovoIconData(IconData(0xE20D, fontFamily: _f));

  /// No volume: a silent speaker.
  static const DovoIconData volumeNone = DovoIconData(IconData(0xE20E, fontFamily: _f));

  /// Low volume: a speaker with one wave.
  static const DovoIconData volumeLow = DovoIconData(IconData(0xE20F, fontFamily: _f));

  /// High volume: a speaker with two waves.
  static const DovoIconData volumeHigh = DovoIconData(IconData(0xE210, fontFamily: _f));

  /// Full screen.
  static const DovoIconData fullscreen = DovoIconData(IconData(0xE211, fontFamily: _f));

  /// Leave full screen.
  static const DovoIconData fullscreenExit = DovoIconData(IconData(0xE212, fontFamily: _f));

  /// Rotate the screen: one arrow circling three quarters of the way, clockwise (owner 2026-12-03).
  static const DovoIconData orientation = DovoIconData(IconData(0xE213, fontFamily: _f));

  /// Headphones: background audio, the headphone test.
  static const DovoIconData headphones = DovoIconData(IconData(0xE214, fontFamily: _f));

  /// Audio and equalizer, or now playing: level bars.
  static const DovoIconData equalizer = DovoIconData(IconData(0xE215, fontFamily: _f));

  /// Colour (brightness, contrast, saturation): a half-filled circle.
  static const DovoIconData colour = DovoIconData(IconData(0xE216, fontFamily: _f));

  /// Keyboard shortcuts, or typing: a keyboard.
  static const DovoIconData keyboard = DovoIconData(IconData(0xE218, fontFamily: _f));

  /// A custom setting: vertical sliders.
  static const DovoIconData adjust = DovoIconData(IconData(0xE219, fontFamily: _f));

  /// The waveform of a clip (the editor's waveform cache): level bars in a clip.
  static const DovoIconData waveform = DovoIconData(IconData(0xE21A, fontFamily: _f));

  /// The player's Audio & Subtitles menu (audio track and subtitle track in one place): a speech
  /// bubble with two subtitle lines.
  static const DovoIconData audioSubtitles = DovoIconData(IconData(0xE21B, fontFamily: _f));

  // Device and tools.

  /// The internet speed test: a speedometer.
  static const DovoIconData speedTest = DovoIconData(IconData(0xE300, fontFamily: _f));

  /// Storage: stacked drives.
  static const DovoIconData storage = DovoIconData(IconData(0xE301, fontFamily: _f));

  /// The network, or checking a stream: radio waves.
  static const DovoIconData network = DovoIconData(IconData(0xE302, fontFamily: _f));

  /// No connection: slashed radio waves.
  static const DovoIconData networkOff = DovoIconData(IconData(0xE303, fontFamily: _f));

  /// A server that can't be reached: a slashed cloud.
  static const DovoIconData cloudOff = DovoIconData(IconData(0xE304, fontFamily: _f));

  /// The profile: a person.
  static const DovoIconData profile = DovoIconData(IconData(0xE305, fontFamily: _f));

  /// Remove the profile: a person with a minus.
  static const DovoIconData personRemove = DovoIconData(IconData(0xE306, fontFamily: _f));

  /// Privacy: a shield with a check.
  static const DovoIconData privacy = DovoIconData(IconData(0xE307, fontFamily: _f));

  /// Help: a question mark in a circle.
  static const DovoIconData help = DovoIconData(IconData(0xE308, fontFamily: _f));

  /// Open-source licences: a certificate with a seal.
  static const DovoIconData licences = DovoIconData(IconData(0xE309, fontFamily: _f));

  /// Terms and legal text: scales.
  static const DovoIconData legal = DovoIconData(IconData(0xE30A, fontFamily: _f));

  /// Email: an envelope.
  static const DovoIconData mail = DovoIconData(IconData(0xE30B, fontFamily: _f));

  /// A phone number: a handset.
  static const DovoIconData phone = DovoIconData(IconData(0xE30C, fontFamily: _f));

  /// A date: a calendar.
  static const DovoIconData calendar = DovoIconData(IconData(0xE30D, fontFamily: _f));

  /// A birthday: a cake with a candle.
  static const DovoIconData birthday = DovoIconData(IconData(0xE30E, fontFamily: _f));

  /// Gestures: a tap with its ripple.
  static const DovoIconData touch = DovoIconData(IconData(0xE30F, fontFamily: _f));

  /// Data usage: a pie chart.
  static const DovoIconData dataUsage = DovoIconData(IconData(0xE310, fontFamily: _f));

  /// Latency (ping): a stopwatch.
  static const DovoIconData latency = DovoIconData(IconData(0xE312, fontFamily: _f));

  /// Jitter: a wave.
  static const DovoIconData jitter = DovoIconData(IconData(0xE313, fontFamily: _f));

  /// Signal strength: rising bars.
  static const DovoIconData signal = DovoIconData(IconData(0xE314, fontFamily: _f));

  /// A redirect or a route: a path between two points.
  static const DovoIconData route = DovoIconData(IconData(0xE315, fontFamily: _f));

  /// Check a link: a checklist.
  static const DovoIconData checklist = DovoIconData(IconData(0xE316, fontFamily: _f));

  /// Media info: a screen with an i.
  static const DovoIconData mediaInfo = DovoIconData(IconData(0xE317, fontFamily: _f));

  /// Time (watch time): a clock.
  static const DovoIconData clock = DovoIconData(IconData(0xE318, fontFamily: _f));

  /// Standard-definition video: SD.
  static const DovoIconData qualitySd = DovoIconData(IconData(0xE319, fontFamily: _f));

  /// High-definition video: HD.
  static const DovoIconData qualityHd = DovoIconData(IconData(0xE31A, fontFamily: _f));

  /// Ultra-HD video: 4K.
  static const DovoIconData quality4k = DovoIconData(IconData(0xE31B, fontFamily: _f));

  /// High quality: HQ.
  static const DovoIconData qualityHigh = DovoIconData(IconData(0xE31C, fontFamily: _f));

  /// An on-device model (the speech-recognition model Auto captions download): a chip.
  static const DovoIconData model = DovoIconData(IconData(0xE31D, fontFamily: _f));

  /// A place (where a photo or video was taken): a map pin.
  static const DovoIconData location = DovoIconData(IconData(0xE31E, fontFamily: _f));

  /// The phone's speaker (Speaker Care, the speaker test): a speaker box with a cone and a tweeter.
  static const DovoIconData speaker = DovoIconData(IconData(0xE31F, fontFamily: _f));

  /// Push water out of a speaker: a drop.
  static const DovoIconData water = DovoIconData(IconData(0xE320, fontFamily: _f));

  /// Shake dust out of a speaker: sound waves pushing three specks away.
  static const DovoIconData dust = DovoIconData(IconData(0xE321, fontFamily: _f));

  /// A longer, thorough clean: a drop with two sparkles.
  static const DovoIconData deepClean = DovoIconData(IconData(0xE322, fontFamily: _f));

  /// The earpiece: a phone with the slot at its top.
  static const DovoIconData earpiece = DovoIconData(IconData(0xE323, fontFamily: _f));

  /// Stereo, left and right: two speaker boxes.
  static const DovoIconData stereo = DovoIconData(IconData(0xE324, fontFamily: _f));

  /// A frequency sweep: a wave whose cycles get closer.
  static const DovoIconData sweep = DovoIconData(IconData(0xE325, fontFamily: _f));

  /// A tone (the tone generator): a sine wave.
  static const DovoIconData tone = DovoIconData(IconData(0xE326, fontFamily: _f));

  /// Measure a speaker (Auto Check): a response curve on axes.
  static const DovoIconData response = DovoIconData(IconData(0xE327, fontFamily: _f));

  /// Every icon, in code-point order.

  // Editor.

  /// A keyframe: a diamond outline.
  static const DovoIconData keyframe = DovoIconData(IconData(0xE400, fontFamily: _f));

  /// A keyframe at the playhead: a filled diamond (same outline as keyframe, filled).
  static const DovoIconData keyframeFilled = DovoIconData(IconData(0xE401, fontFamily: _f));

  /// A timeline marker: a bookmark ribbon (outline).
  static const DovoIconData marker = DovoIconData(IconData(0xE402, fontFamily: _f));

  /// Add a marker: the bookmark ribbon with a plus inside or at its corner.
  static const DovoIconData markerAdd = DovoIconData(IconData(0xE403, fontFamily: _f));

  /// Delete a marker: the bookmark ribbon with a minus.
  static const DovoIconData markerRemove = DovoIconData(IconData(0xE404, fontFamily: _f));

  /// Cut to the clipboard: scissors.
  static const DovoIconData cut = DovoIconData(IconData(0xE405, fontFamily: _f));

  /// Crop: two overlapping crop corners (the classic crop mark).
  static const DovoIconData crop = DovoIconData(IconData(0xE406, fontFamily: _f));

  /// Flip (mirror): two triangles facing each other across a dashed vertical line.
  static const DovoIconData flip = DovoIconData(IconData(0xE407, fontFamily: _f));

  /// Transform / move freely: a four-way arrow (cross with arrowheads).
  static const DovoIconData transform = DovoIconData(IconData(0xE408, fontFamily: _f));

  /// Snapping on the timeline: a horseshoe magnet.
  static const DovoIconData snap = DovoIconData(IconData(0xE409, fontFamily: _f));

  /// Height (track height): a vertical double-headed arrow between two short horizontal bars.
  static const DovoIconData height = DovoIconData(IconData(0xE40A, fontFamily: _f));

  /// Jump to the previous edit point: a vertical bar at the left with an arrow pointing to it from
  /// the right.
  static const DovoIconData editPrev = DovoIconData(IconData(0xE40B, fontFamily: _f));

  /// Jump to the next edit point: mirror of editPrev (arrow pointing right to a bar at the right).
  static const DovoIconData editNext = DovoIconData(IconData(0xE40C, fontFamily: _f));

  /// Move the playhead here: a crosshair (circle with four ticks and a centre dot).
  static const DovoIconData jumpTo = DovoIconData(IconData(0xE40D, fontFamily: _f));

  /// Centre the view on the playhead: four corner brackets round a filled dot.
  static const DovoIconData centre = DovoIconData(IconData(0xE40E, fontFamily: _f));

  /// Zoom to fit: four corner brackets round a horizontal double-headed arrow.
  static const DovoIconData zoomFit = DovoIconData(IconData(0xE40F, fontFamily: _f));

  /// Delete a gap: a space-bar bracket (a U-shaped open bracket lying flat) with an x above it or
  /// in it.
  static const DovoIconData gapDelete = DovoIconData(IconData(0xE410, fontFamily: _f));

  /// Move to another track: two stacked horizontal bars (tracks) with a vertical arrow between
  /// them.
  static const DovoIconData trackMove = DovoIconData(IconData(0xE411, fontFamily: _f));

  /// Apply to all: a double check mark.
  static const DovoIconData applyAll = DovoIconData(IconData(0xE412, fontFamily: _f));

  /// Freeze frame (a still frame from a clip): a snowflake.
  static const DovoIconData freeze = DovoIconData(IconData(0xE413, fontFamily: _f));

  /// Play backwards / reversed clip: a filled play triangle pointing left.
  static const DovoIconData reverse = DovoIconData(IconData(0xE414, fontFamily: _f));

  /// A ramp / fade curve: an S-curve rising from bottom-left to top-right with dots at its ends.
  static const DovoIconData ramp = DovoIconData(IconData(0xE415, fontFamily: _f));

  /// Detach / extract audio from a clip: a horizontal bar splitting into two branches (like a Y on
  /// its side).
  static const DovoIconData detach = DovoIconData(IconData(0xE416, fontFamily: _f));

  /// Processing / waiting: an hourglass.
  static const DovoIconData pending = DovoIconData(IconData(0xE417, fontFamily: _f));

  /// Background tasks: a clipboard with a small clock.
  static const DovoIconData tasks = DovoIconData(IconData(0xE418, fontFamily: _f));

  /// A rendered preview / render cache: a film frame (rectangle with sprocket ticks on the top and
  /// bottom edges) with a small sparkle.
  static const DovoIconData render = DovoIconData(IconData(0xE419, fontFamily: _f));

  /// Frame rate: a film strip (rectangle with sprocket holes) with a small dial/gauge needle.
  static const DovoIconData frameRate = DovoIconData(IconData(0xE41A, fontFamily: _f));

  /// Save: a floppy disk.
  static const DovoIconData save = DovoIconData(IconData(0xE41B, fontFamily: _f));

  /// A recovered autosave: a page with a circular arrow on it.
  static const DovoIconData recovery = DovoIconData(IconData(0xE41C, fontFamily: _f));

  /// Needs a newer app version: a phone outline with a down arrow on its screen.
  static const DovoIconData update = DovoIconData(IconData(0xE41D, fontFamily: _f));

  /// Not enough storage: a memory card (rectangle with a cut corner) with an exclamation mark.
  static const DovoIconData storageWarning = DovoIconData(IconData(0xE41E, fontFamily: _f));

  /// Missing / unlinked media: a broken chain (two chain links pulled apart with small break
  /// ticks).
  static const DovoIconData linkOff = DovoIconData(IconData(0xE41F, fontFamily: _f));

  /// Minimise the window: a short horizontal line low in the box.
  static const DovoIconData windowMinimize = DovoIconData(IconData(0xE420, fontFamily: _f));

  /// Maximise the window: a rounded square outline.
  static const DovoIconData windowMaximize = DovoIconData(IconData(0xE421, fontFamily: _f));

  /// Keep the window on top: a push pin (outline).
  static const DovoIconData pin = DovoIconData(IconData(0xE422, fontFamily: _f));

  /// Pinned on top: the same push pin, filled.
  static const DovoIconData pinFilled = DovoIconData(IconData(0xE423, fontFamily: _f));

  /// An overlay (picture in picture on the edit): a large rounded frame with a smaller filled frame
  /// placed over its lower-right corner.
  static const DovoIconData overlay = DovoIconData(IconData(0xE424, fontFamily: _f));

  /// Caption position: a rounded square with a short thick bar near its bottom and an up/down arrow
  /// above the bar.
  static const DovoIconData captionPosition = DovoIconData(IconData(0xE425, fontFamily: _f));

  /// Aspect ratio: a rounded rectangle with two inner corner marks (top-left and bottom-right).
  static const DovoIconData aspectRatio = DovoIconData(IconData(0xE426, fontFamily: _f));

  /// Safe area guides: a rounded rectangle with a dashed rectangle inside it.
  static const DovoIconData safeArea = DovoIconData(IconData(0xE427, fontFamily: _f));

  /// A mask: a rounded square with a filled circle inside (circle cut out of the frame look).
  static const DovoIconData mask = DovoIconData(IconData(0xE428, fontFamily: _f));

  /// Blur: a grid of dots that get smaller toward the edges (3x3 dots, centre largest).
  static const DovoIconData blur = DovoIconData(IconData(0xE429, fontFamily: _f));

  /// Vignette: a rounded rectangle with a soft oval inside (an oval outline inset in the frame).
  static const DovoIconData vignette = DovoIconData(IconData(0xE42A, fontFamily: _f));

  /// Chroma key (remove a colour background): a person silhouette (head and shoulders) in front of
  /// a hatched / striped backdrop square.
  static const DovoIconData chromaKey = DovoIconData(IconData(0xE42B, fontFamily: _f));

  /// Compare before and after: a rounded square split by a vertical line, the left half filled.
  static const DovoIconData compare = DovoIconData(IconData(0xE42C, fontFamily: _f));

  /// Colour looks (filters, LUTs) and a colour choice: an artist's palette with three filled dots
  /// and a thumb notch.
  static const DovoIconData palette = DovoIconData(IconData(0xE42D, fontFamily: _f));

  /// Fill colour (background colour of text): a tipped paint bucket, half full, with a drop.
  static const DovoIconData fillColour = DovoIconData(IconData(0xE42E, fontFamily: _f));

  /// Text colour: a letter A above a short thick filled bar.
  static const DovoIconData textColour = DovoIconData(IconData(0xE42F, fontFamily: _f));

  /// A font (import a font, the font tool): an uppercase A and a lowercase a side by side (Aa).
  static const DovoIconData font = DovoIconData(IconData(0xE430, fontFamily: _f));

  /// Bold: a heavy B.
  static const DovoIconData bold = DovoIconData(IconData(0xE431, fontFamily: _f));

  /// Italic: a slanted I with serifs (two short bars and a slanted stem).
  static const DovoIconData italic = DovoIconData(IconData(0xE432, fontFamily: _f));

  /// Clear text formatting: a T with a small x at its lower right.
  static const DovoIconData formatClear = DovoIconData(IconData(0xE433, fontFamily: _f));

  /// Align text left: four horizontal lines, left-aligned, alternating long and short.
  static const DovoIconData alignLeft = DovoIconData(IconData(0xE434, fontFamily: _f));

  /// Align text centre: four horizontal lines, centred, alternating long and short.
  static const DovoIconData alignCenter = DovoIconData(IconData(0xE435, fontFamily: _f));

  /// Align text right: four horizontal lines, right-aligned, alternating long and short.
  static const DovoIconData alignRight = DovoIconData(IconData(0xE436, fontFamily: _f));

  /// Place at the top: a horizontal bar at the top with an arrow pointing up to it.
  static const DovoIconData alignTop = DovoIconData(IconData(0xE437, fontFamily: _f));

  /// Place at the bottom: a horizontal bar at the bottom with an arrow pointing down to it.
  static const DovoIconData alignBottom = DovoIconData(IconData(0xE439, fontFamily: _f));

  /// Bring forward (layer order): two overlapping rounded squares, the front one filled.
  static const DovoIconData bringForward = DovoIconData(IconData(0xE43A, fontFamily: _f));

  /// Send backward (layer order): two overlapping rounded squares, the back one filled and the
  /// front one outlined.
  static const DovoIconData sendBackward = DovoIconData(IconData(0xE43B, fontFamily: _f));

  /// Transitions (the tool): two rounded rectangles overlapping in the middle, the overlap region
  /// filled.
  static const DovoIconData transition = DovoIconData(IconData(0xE43C, fontFamily: _f));

  /// Fade transition: a rounded square in three vertical bands: solid, dotted, empty.
  static const DovoIconData transitionFade = DovoIconData(IconData(0xE43D, fontFamily: _f));

  /// Cross dissolve: two overlapping circles (Venn), the overlap filled.
  static const DovoIconData transitionDissolve = DovoIconData(IconData(0xE43E, fontFamily: _f));

  /// Dip to black: a rounded frame with a dipping curve, the dip filled.
  static const DovoIconData transitionDipBlack = DovoIconData(IconData(0xE43F, fontFamily: _f));

  /// Dip to white: a rounded frame with the same dipping curve, the dip left empty.
  static const DovoIconData transitionDipWhite = DovoIconData(IconData(0xE440, fontFamily: _f));

  /// Wipe: a rounded frame with a vertical line and a small arrow pushing right.
  static const DovoIconData transitionWipe = DovoIconData(IconData(0xE441, fontFamily: _f));

  /// Slide transition: two side-by-side rounded rectangles with a right arrow beneath them.
  static const DovoIconData transitionSlide = DovoIconData(IconData(0xE442, fontFamily: _f));

  /// Direction up: a straight arrow pointing up.
  static const DovoIconData arrowUp = DovoIconData(IconData(0xE443, fontFamily: _f));

  /// Direction down: a straight arrow pointing down.
  static const DovoIconData arrowDown = DovoIconData(IconData(0xE444, fontFamily: _f));

  /// Direction left: a straight arrow pointing left.
  static const DovoIconData arrowLeft = DovoIconData(IconData(0xE445, fontFamily: _f));

  /// Direction right: a straight arrow pointing right.
  static const DovoIconData arrowRight = DovoIconData(IconData(0xE446, fontFamily: _f));

  /// Add a caption: a speech/caption box (rounded rectangle with a tail) with a plus inside.
  static const DovoIconData captionAdd = DovoIconData(IconData(0xE447, fontFamily: _f));

  /// Caption presets / styles: two stacked rounded cards, offset, the front one with a short line.
  static const DovoIconData captionStyle = DovoIconData(IconData(0xE448, fontFamily: _f));

  /// A transcript: a speech bubble with three text lines inside.
  static const DovoIconData transcript = DovoIconData(IconData(0xE449, fontFamily: _f));

  /// Burn captions into the video: a flame.
  static const DovoIconData burnIn = DovoIconData(IconData(0xE44A, fontFamily: _f));

  /// Karaoke captions: a music note beside three horizontal lines.
  static const DovoIconData karaoke = DovoIconData(IconData(0xE44B, fontFamily: _f));

  /// Translate: a large letter A and a smaller CJK-like character (or two speech bubbles with A and
  /// a glyph).
  static const DovoIconData translate = DovoIconData(IconData(0xE44C, fontFamily: _f));

  /// Timing (cue timing, word timings): a stopwatch with a filled quarter of elapsed time.
  static const DovoIconData timing = DovoIconData(IconData(0xE44D, fontFamily: _f));

  /// The spoken language / listening: an ear.
  static const DovoIconData listen = DovoIconData(IconData(0xE44E, fontFamily: _f));

  /// A microphone / record a voiceover: a capsule microphone on a stand arc.
  static const DovoIconData mic = DovoIconData(IconData(0xE44F, fontFamily: _f));

  /// Microphone off: the microphone with a slash (use an erase path for the gap, like folderOff /
  /// subtitlesOff).
  static const DovoIconData micOff = DovoIconData(IconData(0xE450, fontFamily: _f));

  /// Speakers (who is speaking): a head-and-shoulders person with sound arcs in front of the face.
  static const DovoIconData speakers = DovoIconData(IconData(0xE451, fontFamily: _f));

  /// No speech found: the speaking person with a slash (erase gap + stroke).
  static const DovoIconData noSpeech = DovoIconData(IconData(0xE452, fontFamily: _f));

  /// Ask AI: a speech bubble with a small sparkle inside.
  static const DovoIconData askAi = DovoIconData(IconData(0xE453, fontFamily: _f));

  /// Review suggestions: a list of three lines with a check on the first and an x on the second.
  static const DovoIconData review = DovoIconData(IconData(0xE454, fontFamily: _f));

  /// An emoji: a smiling face.
  static const DovoIconData emoji = DovoIconData(IconData(0xE455, fontFamily: _f));

  /// Remove characters (remove emojis): a backspace key (pentagon pointing left) with an x inside.
  static const DovoIconData backspace = DovoIconData(IconData(0xE456, fontFamily: _f));

  /// Beauty / face retouch: a face outline with a small sparkle beside it.
  static const DovoIconData beauty = DovoIconData(IconData(0xE457, fontFamily: _f));

  /// Animation (in/out motion): a filled ball with two trailing motion arcs.
  static const DovoIconData animation = DovoIconData(IconData(0xE458, fontFamily: _f));

  /// A note on a marker: a sticky note with a folded bottom-right corner and two short text lines.
  static const DovoIconData note = DovoIconData(IconData(0xE459, fontFamily: _f));

  /// Notify when done: a bell with two small ringing arcs.
  static const DovoIconData notify = DovoIconData(IconData(0xE45A, fontFamily: _f));

  /// Hidden (a hidden track): an eye with a slash (erase gap + stroke).
  static const DovoIconData hidden = DovoIconData(IconData(0xE45B, fontFamily: _f));

  /// No search results: the magnifier with a slash from top right to bottom left, clear of the
  /// handle (erase gap + stroke).
  static const DovoIconData searchOff = DovoIconData(IconData(0xE45C, fontFamily: _f));

  /// Haptic feedback: a phone outline with short vibration lines on both sides.
  static const DovoIconData haptics = DovoIconData(IconData(0xE45D, fontFamily: _f));

  /// Online / not downloaded yet: a cloud outline.
  static const DovoIconData cloud = DovoIconData(IconData(0xE45E, fontFamily: _f));

  /// A fast proxy (proxy media ready, proxy generation): a lightning bolt, filled.
  static const DovoIconData bolt = DovoIconData(IconData(0xE45F, fontFamily: _f));

  /// None (no filter, no transition): a circle with a diagonal slash.
  static const DovoIconData none = DovoIconData(IconData(0xE460, fontFamily: _f));

  /// A status dot: a filled circle about 10 units wide, centred.
  static const DovoIconData dot = DovoIconData(IconData(0xE461, fontFamily: _f));

  /// Rename: a text field (rounded rectangle) with a text cursor (I-beam) at its right.
  static const DovoIconData rename = DovoIconData(IconData(0xE462, fontFamily: _f));

  /// A starting point (the first row of the edit history): a flag on a pole.
  static const DovoIconData flag = DovoIconData(IconData(0xE463, fontFamily: _f));

  /// Ripple editing (later clips close the gap): two clips on a track with an arrow pulling the
  /// second one left.
  static const DovoIconData ripple = DovoIconData(IconData(0xE464, fontFamily: _f));

  /// Recognise and select text in a photo (Live Text): four rounded corner brackets framing
  /// three horizontal text lines.
  static const DovoIconData liveText = DovoIconData(IconData(0xE465, fontFamily: _f));

  // Photo tools.

  /// Convert to another format: a photo, and a square with an arrow out to its corner.
  static const DovoIconData convert = DovoIconData(IconData(0xE500, fontFamily: _f));

  /// Resize (new pixel size): a small picture in a corner and an arrow out to the far corner of a bigger one.
  static const DovoIconData resize = DovoIconData(IconData(0xE501, fontFamily: _f));

  /// A border or frame around a picture: a rounded square holding a filled one.
  static const DovoIconData border = DovoIconData(IconData(0xE502, fontFamily: _f));

  /// A picture in a device or window frame: a window with its title bar and dots, a hill inside.
  static const DovoIconData deviceFrame = DovoIconData(IconData(0xE503, fontFamily: _f));

  /// Combine photos into one: two photos side by side in one frame.
  static const DovoIconData collage = DovoIconData(IconData(0xE504, fontFamily: _f));

  /// A contact sheet: a page of small filled thumbnails, three by three.
  static const DovoIconData contactSheet = DovoIconData(IconData(0xE505, fontFamily: _f));

  /// Split a photo into tiles: a photo cut into four by a cross-shaped gap.
  static const DovoIconData splitTiles = DovoIconData(IconData(0xE506, fontFamily: _f));

  /// Remove the background: a filled person inside four selection corners.
  static const DovoIconData removeBackground = DovoIconData(IconData(0xE507, fontFamily: _f));

  /// The colours in a photo: a photo whose bottom band is split into three swatches.
  static const DovoIconData photoColours = DovoIconData(IconData(0xE508, fontFamily: _f));

  /// Make a GIF: a box with GIF in it, opening at its corner for a plus.
  static const DovoIconData gif = DovoIconData(IconData(0xE509, fontFamily: _f));

  /// A GIF's frames as photos: a GIF box, and a photo coming out of it in front.
  static const DovoIconData gifFrames = DovoIconData(IconData(0xE50A, fontFamily: _f));

  /// A wallpaper: a phone whose screen is filled by a hill, the clock line at its top.
  static const DovoIconData wallpaper = DovoIconData(IconData(0xE50B, fontFamily: _f));

  /// The pages of a PDF as photos: a page with a folded corner holding a hill and the sun.
  static const DovoIconData pdfToPhotos = DovoIconData(IconData(0xE50C, fontFamily: _f));

  /// The photo tools as a set: a photo with a sparkle at its corner.
  static const DovoIconData photoTools = DovoIconData(IconData(0xE50D, fontFamily: _f));

  /// Photos made into a PDF: a page with a folded corner holding a hill and the sun, no frame.
  static const DovoIconData photosToPdf = DovoIconData(IconData(0xE50E, fontFamily: _f));

  static const List<DovoIconData> values = [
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
    videoPlaylist,
    videoPlaylistAdd,
    videoPlaylistRemove,
    queue,
    addToQueue,
    playNext,
    project,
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
    settings,
    import,
    export,
    download,
    upload,
    edit,
    editPhoto,
    editVideo,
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
    keyboard,
    adjust,
    waveform,
    audioSubtitles,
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
    speaker,
    water,
    dust,
    deepClean,
    earpiece,
    stereo,
    sweep,
    tone,
    response,
    keyframe,
    keyframeFilled,
    marker,
    markerAdd,
    markerRemove,
    cut,
    crop,
    flip,
    transform,
    snap,
    height,
    editPrev,
    editNext,
    jumpTo,
    centre,
    zoomFit,
    gapDelete,
    trackMove,
    applyAll,
    freeze,
    reverse,
    ramp,
    detach,
    pending,
    tasks,
    render,
    frameRate,
    save,
    recovery,
    update,
    storageWarning,
    linkOff,
    windowMinimize,
    windowMaximize,
    pin,
    pinFilled,
    overlay,
    captionPosition,
    aspectRatio,
    safeArea,
    mask,
    blur,
    vignette,
    chromaKey,
    compare,
    palette,
    fillColour,
    textColour,
    font,
    bold,
    italic,
    formatClear,
    alignLeft,
    alignCenter,
    alignRight,
    alignTop,
    alignBottom,
    bringForward,
    sendBackward,
    transition,
    transitionFade,
    transitionDissolve,
    transitionDipBlack,
    transitionDipWhite,
    transitionWipe,
    transitionSlide,
    arrowUp,
    arrowDown,
    arrowLeft,
    arrowRight,
    captionAdd,
    captionStyle,
    transcript,
    burnIn,
    karaoke,
    translate,
    timing,
    listen,
    mic,
    micOff,
    speakers,
    noSpeech,
    askAi,
    review,
    emoji,
    backspace,
    beauty,
    animation,
    note,
    notify,
    hidden,
    searchOff,
    haptics,
    cloud,
    bolt,
    none,
    dot,
    rename,
    flag,
    ripple,
    liveText,
    convert,
    resize,
    border,
    deviceFrame,
    collage,
    contactSheet,
    splitTiles,
    removeBackground,
    photoColours,
    gif,
    gifFrames,
    wallpaper,
    pdfToPhotos,
    photoTools,
    photosToPdf,
  ];

  /// The drawing of each icon, by code point.
  static const Map<int, DovoIconDrawing> drawings = {
    0xE000: DovoIconDrawing('video', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M10.5 9.3v5.4L15 12z'),
      DovoIconPath.stroke('M10.5 9.3v5.4L15 12z'),
    ]),
    0xE001: DovoIconDrawing('videos', [
      DovoIconPath.stroke('M5.5 4h13'),
      DovoIconPath.stroke('M5.5 7.5h13a2.5 2.5 0 0 1 2.5 2.5v8a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-8a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.fill('M10.6 11.4v5.2l4.3-2.6z'),
      DovoIconPath.stroke('M10.6 11.4v5.2l4.3-2.6z'),
    ]),
    0xE002: DovoIconDrawing('photo', [
      DovoIconPath.stroke('M6 4h12a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-12a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M3.5 15.5l4.1-4.1a1.5 1.5 0 0 1 2.1 0l8 8M13.4 15.1l1.7-1.7a1.5 1.5 0 0 1 2.1 0l3.3 3.3'),
      DovoIconPath.fill('M13.9 8.6a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
    ]),
    0xE003: DovoIconDrawing('photos', [
      DovoIconPath.stroke('M4.6 13.2L3.4 9.9a2 2 0 0 1 1.2 -2.6l6.6 -2.4a2 2 0 0 1 2.6 1.2'),
      DovoIconPath.stroke('M9.5 8.5h9a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-9a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M7.8 17.8l3.1 -3.1a1.3 1.3 0 0 1 1.8 0l5.3 5.3M15.6 17l.9 -.9a1.3 1.3 0 0 1 1.8 0l2 2'),
      DovoIconPath.fill('M15.3 12.1a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
    ]),
    0xE004: DovoIconDrawing('livePhoto', [
      DovoIconPath.fill('M10.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
      DovoIconPath.stroke('M7 12a5 5 0 1 0 10 0a5 5 0 1 0 -10 0z'),
      DovoIconPath.fill('M11.05 3.2a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM15.45 4.38a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM18.67 7.6a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM19.85 12a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM18.67 16.4a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM15.45 19.62a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM11.05 20.8a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM6.65 19.62a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM3.43 16.4a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM2.25 12a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM3.43 7.6a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0zM6.65 4.38a0.95 0.95 0 1 0 1.9 0a0.95 0.95 0 1 0 -1.9 0z'),
    ]),
    0xE005: DovoIconDrawing('photoAdd', [
      DovoIconPath.stroke('M20 12.5V17a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3h5.5'),
      DovoIconPath.stroke('M4 16.5l3.8-3.8a1.5 1.5 0 0 1 2.1 0l6.2 6.2M14 15.8l.9-.9a1.5 1.5 0 0 1 2.1 0l3 3'),
      DovoIconPath.stroke('M18 2.5v6M15 5.5h6'),
    ]),
    0xE006: DovoIconDrawing('photoOff', [
      DovoIconPath.stroke('M6 4h12a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-12a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M3.5 15.5l4.1-4.1a1.5 1.5 0 0 1 2.1 0l8 8M13.4 15.1l1.7-1.7a1.5 1.5 0 0 1 2.1 0l3.3 3.3'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE007: DovoIconDrawing('file', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
    ]),
    0xE008: DovoIconDrawing('document', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M8.5 13h7M8.5 16.5h4.5'),
    ]),
    0xE009: DovoIconDrawing('text', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M8.5 11.5h7M12 11.5v7'),
    ]),
    0xE00A: DovoIconDrawing('pdf', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M10 18.5v-7h2.5a2.25 2.25 0 0 1 0 4.5H10'),
    ]),
    0xE00B: DovoIconDrawing('word', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M7.9 11.5l1.8 7 2.3-5 2.3 5 1.8-7'),
    ]),
    0xE00C: DovoIconDrawing('excel', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M8 11.5h8v7H8zM8 15h8M12 11.5v7'),
    ]),
    0xE00D: DovoIconDrawing('powerpoint', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M15 15.5a3.5 3.5 0 1 1-3.5-3.5v3.5z'),
      DovoIconPath.fill('M12.4 11.1a3.5 3.5 0 0 1 3.5 3.5h-3.5z'),
    ]),
    0xE00E: DovoIconDrawing('audio', [
      DovoIconPath.stroke('M9 17.5V6.2L19 4v11'),
      DovoIconPath.fill('M4.2 17.5a2.4 2.4 0 1 0 4.8 0a2.4 2.4 0 1 0 -4.8 0z'),
      DovoIconPath.fill('M14.2 15a2.4 2.4 0 1 0 4.8 0a2.4 2.4 0 1 0 -4.8 0z'),
    ]),
    0xE00F: DovoIconDrawing('folder', [
      DovoIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
    ]),
    0xE010: DovoIconDrawing('folderOpen', [
      DovoIconPath.stroke('M3 17.5v-10A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.2a2.5 2.5 0 0 1 2.5 2.5v1'),
      DovoIconPath.stroke('M3 17.5l2.2-5.2A2 2 0 0 1 7 11h13.3a1.2 1.2 0 0 1 1.1 1.7l-2.3 5.7a2.5 2.5 0 0 1-2.3 1.6H5.5A2.5 2.5 0 0 1 3 17.5z'),
    ]),
    0xE011: DovoIconDrawing('folderAdd', [
      DovoIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DovoIconPath.stroke('M12 10.7v6M9 13.7h6'),
    ]),
    0xE012: DovoIconDrawing('folderOff', [
      DovoIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE013: DovoIconDrawing('move', [
      DovoIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DovoIconPath.stroke('M8.5 13.7h7M12.6 10.8l2.9 2.9-2.9 2.9'),
    ]),
    0xE015: DovoIconDrawing('videoPlaylist', [
      DovoIconPath.fill('M4 4.8v7.4l6.2-3.7z'),
      DovoIconPath.stroke('M4 4.8v7.4l6.2-3.7z'),
      DovoIconPath.stroke('M13.5 6.2h7M13.5 10.8h7M4 15.5h16.5M4 20h16.5'),
    ]),
    0xE016: DovoIconDrawing('videoPlaylistAdd', [
      DovoIconPath.stroke('M4 6h12M4 11h12M4 16h6.5'),
      DovoIconPath.stroke('M17.5 13.5v7M14 17h7'),
    ]),
    0xE017: DovoIconDrawing('videoPlaylistRemove', [
      DovoIconPath.stroke('M4 6h12M4 11h12M4 16h6.5'),
      DovoIconPath.stroke('M14 16.5h7'),
    ]),
    0xE018: DovoIconDrawing('queue', [
      DovoIconPath.stroke('M4 6h13M4 11h13M4 16h6.5'),
      DovoIconPath.fill('M15 13.6v6.3l5-3.15z'),
      DovoIconPath.stroke('M15 13.6v6.3l5-3.15z'),
    ]),
    0xE019: DovoIconDrawing('addToQueue', [
      DovoIconPath.stroke('M5.5 4h13'),
      DovoIconPath.stroke('M5.5 7.5h13a2.5 2.5 0 0 1 2.5 2.5v8a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-8a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M12 11v6M9 14h6'),
    ]),
    0xE01A: DovoIconDrawing('playNext', [
      DovoIconPath.stroke('M5.5 4h13'),
      DovoIconPath.stroke('M5.5 7.5h13a2.5 2.5 0 0 1 2.5 2.5v8a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-8a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.fill('M10.6 11.4v5.2l4.3-2.6z'),
      DovoIconPath.stroke('M10.6 11.4v5.2l4.3-2.6z'),
    ]),
    0xE01B: DovoIconDrawing('project', [
      DovoIconPath.stroke('M3 10h18v8a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 18zM3 10V6.5A2.5 2.5 0 0 1 5.5 4h13A2.5 2.5 0 0 1 21 6.5V10'),
      DovoIconPath.stroke('M9.5 4 7 10M15.5 4 13 10'),
    ]),
    0xE01D: DovoIconDrawing('library', [
      DovoIconPath.fill('M5.6 3.4H9.2A2.2 2.2 0 0 1 11.4 5.6V9.2A2.2 2.2 0 0 1 9.2 11.4H5.6A2.2 2.2 0 0 1 3.4 9.2V5.6A2.2 2.2 0 0 1 5.6 3.4zM5.6 12.6H9.2A2.2 2.2 0 0 1 11.4 14.8V18.4A2.2 2.2 0 0 1 9.2 20.6H5.6A2.2 2.2 0 0 1 3.4 18.4V14.8A2.2 2.2 0 0 1 5.6 12.6zM15.3 3.4H18.4A2.2 2.2 0 0 1 20.6 5.6V18.4A2.2 2.2 0 0 1 18.4 20.6H15.3A2.2 2.2 0 0 1 13.1 18.4V5.6A2.2 2.2 0 0 1 15.3 3.4z'),
    ]),
    0xE01E: DovoIconDrawing('link', [
      DovoIconPath.stroke('M13.13 15.96L11.29 17.8A3.6 3.6 0 0 1 6.2 12.71L8.04 10.87M10.87 8.04L12.71 6.2A3.6 3.6 0 0 1 17.8 11.29L15.96 13.13M9.88 14.12L14.12 9.88'),
    ]),
    0xE01F: DovoIconDrawing('web', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M12 3a4 9 0 0 1 0 18 4 9 0 0 1 0-18zM3.5 12h17'),
    ]),
    0xE020: DovoIconDrawing('stream', [
      DovoIconPath.fill('M10 12a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
      DovoIconPath.stroke('M8.5 15.5a5 5 0 0 1 0-7M15.5 8.5a5 5 0 0 1 0 7M5.6 18.4a9 9 0 0 1 0-12.8M18.4 5.6a9 9 0 0 1 0 12.8'),
    ]),
    0xE021: DovoIconDrawing('folderVideo', [
      DovoIconPath.stroke('M3 7.5A2.5 2.5 0 0 1 5.5 5h3.3a2 2 0 0 1 1.5.7l1.5 1.8h6.7A2.5 2.5 0 0 1 21 10v7.5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z'),
      DovoIconPath.fill('M10.3 11.2v5L14.5 13.7z'),
      DovoIconPath.stroke('M10.3 11.2v5L14.5 13.7z'),
    ]),
    0xE022: DovoIconDrawing('device', [
      DovoIconPath.stroke('M8.5 2.5h7a2.5 2.5 0 0 1 2.5 2.5v14a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 6 19v-14a2.5 2.5 0 0 1 2.5-2.5z'),
      DovoIconPath.stroke('M11 18.5h2'),
      DovoIconPath.fill('M10.6 8.8v4.4l3.6-2.2z'),
      DovoIconPath.stroke('M10.6 8.8v4.4l3.6-2.2z'),
    ]),
    0xE100: DovoIconDrawing('play', [
      DovoIconPath.fill('M8 5.6v12.8L18.4 12z'),
      DovoIconPath.stroke('M8 5.6v12.8L18.4 12z'),
    ]),
    0xE101: DovoIconDrawing('pause', [
      DovoIconPath.fill('M7.3 5h1.4a1.3 1.3 0 0 1 1.3 1.3v11.4a1.3 1.3 0 0 1 -1.3 1.3h-1.4a1.3 1.3 0 0 1 -1.3 -1.3v-11.4a1.3 1.3 0 0 1 1.3 -1.3z'),
      DovoIconPath.fill('M15.3 5h1.4a1.3 1.3 0 0 1 1.3 1.3v11.4a1.3 1.3 0 0 1 -1.3 1.3h-1.4a1.3 1.3 0 0 1 -1.3 -1.3v-11.4a1.3 1.3 0 0 1 1.3 -1.3z'),
    ]),
    0xE102: DovoIconDrawing('stop', [
      DovoIconPath.fill('M8 6h8a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-8a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2z'),
    ]),
    0xE103: DovoIconDrawing('replay', [
      DovoIconPath.stroke('M4.5 12a7.5 7.5 0 1 0 2.2-5.3L4.5 8.9'),
      DovoIconPath.stroke('M4.5 4.5v4.4h4.4'),
      DovoIconPath.fill('M10.6 9.9v4.2l3.5-2.1z'),
      DovoIconPath.stroke('M10.6 9.9v4.2l3.5-2.1z'),
    ]),
    0xE104: DovoIconDrawing('skipNext', [
      DovoIconPath.fill('M5.8 6.5v11L14.6 12z'),
      DovoIconPath.stroke('M5.8 6.5v11L14.6 12z'),
      DovoIconPath.stroke('M18.5 6v12'),
    ]),
    0xE105: DovoIconDrawing('skipPrevious', [
      DovoIconPath.fill('M18.2 6.5v11L9.4 12z'),
      DovoIconPath.stroke('M18.2 6.5v11L9.4 12z'),
      DovoIconPath.stroke('M5.5 6v12'),
    ]),
    0xE106: DovoIconDrawing('seekForward', [
      DovoIconPath.fill('M3.8 7.3v9.4l7.2-4.7z'),
      DovoIconPath.stroke('M3.8 7.3v9.4l7.2-4.7z'),
      DovoIconPath.fill('M12.8 7.3v9.4L20 12z'),
      DovoIconPath.stroke('M12.8 7.3v9.4L20 12z'),
    ]),
    0xE107: DovoIconDrawing('seekBack', [
      DovoIconPath.fill('M20.2 7.3v9.4L13 12z'),
      DovoIconPath.stroke('M20.2 7.3v9.4L13 12z'),
      DovoIconPath.fill('M11.2 7.3v9.4L4 12z'),
      DovoIconPath.stroke('M11.2 7.3v9.4L4 12z'),
    ]),
    0xE108: DovoIconDrawing('shuffle', [
      DovoIconPath.stroke('M3 17h2.6a4 4 0 0 0 3.3-1.8l5.7-8.4A4 4 0 0 1 17.9 5H21M3 7h2.6a4 4 0 0 1 3.3 1.8l.7 1M14.1 14.3l.5.9a4 4 0 0 0 3.3 1.8H21'),
      DovoIconPath.stroke('M18.5 2.5 21 5l-2.5 2.5M18.5 14.5 21 17l-2.5 2.5'),
    ]),
    0xE109: DovoIconDrawing('repeat', [
      DovoIconPath.stroke('M17 2.5 20 5.5l-3 3M4 11.5V10a4.5 4.5 0 0 1 4.5-4.5H20M7 21.5 4 18.5l3-3M20 12.5V14a4.5 4.5 0 0 1-4.5 4.5H4'),
    ]),
    0xE10A: DovoIconDrawing('repeatOne', [
      DovoIconPath.stroke('M17 2.5 20 5.5l-3 3M4 11.5V10a4.5 4.5 0 0 1 4.5-4.5H20M7 21.5 4 18.5l3-3M20 12.5V14a4.5 4.5 0 0 1-4.5 4.5H4'),
      DovoIconPath.stroke('M11 10.6l1.3-.9v4.6'),
    ]),
    0xE10B: DovoIconDrawing('add', [
      DovoIconPath.stroke('M12 5v14M5 12h14'),
    ]),
    0xE10C: DovoIconDrawing('remove', [
      DovoIconPath.stroke('M5 12h14'),
    ]),
    0xE10D: DovoIconDrawing('close', [
      DovoIconPath.stroke('M6.5 6.5l11 11M17.5 6.5l-11 11'),
    ]),
    0xE10E: DovoIconDrawing('clear', [
      DovoIconPath.fill('M2.5 12a9.5 9.5 0 1 0 19 0a9.5 9.5 0 1 0 -19 0z'),
      DovoIconPath.erase('M9 9l6 6M15 9l-6 6', width: 1.8),
    ]),
    0xE10F: DovoIconDrawing('back', [
      DovoIconPath.stroke('M15 4.5 7.5 12l7.5 7.5'),
    ]),
    0xE110: DovoIconDrawing('chevronRight', [
      DovoIconPath.stroke('M9.5 5.5 16 12l-6.5 6.5'),
    ]),
    0xE111: DovoIconDrawing('chevronLeft', [
      DovoIconPath.stroke('M14.5 5.5 8 12l6.5 6.5'),
    ]),
    0xE112: DovoIconDrawing('chevronDown', [
      DovoIconPath.stroke('M5.5 9 12 15.5 18.5 9'),
    ]),
    0xE113: DovoIconDrawing('chevronUp', [
      DovoIconPath.stroke('M5.5 15 12 8.5l6.5 6.5'),
    ]),
    0xE114: DovoIconDrawing('more', [
      DovoIconPath.fill('M3.7 12a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0 -3.6 0zM10.2 12a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0 -3.6 0zM16.7 12a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0 -3.6 0z'),
    ]),
    0xE115: DovoIconDrawing('share', [
      DovoIconPath.stroke('M8.5 10H7a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-7a2 2 0 0 0-2-2h-1.5'),
      DovoIconPath.stroke('M12 3v11.5M8.5 6.5 12 3l3.5 3.5'),
    ]),
    0xE116: DovoIconDrawing('delete', [
      DovoIconPath.stroke('M4 6.5h16M9 6.5V5a1.5 1.5 0 0 1 1.5-1.5h3A1.5 1.5 0 0 1 15 5v1.5M6 6.5l.9 12.2a2 2 0 0 0 2 1.8h6.2a2 2 0 0 0 2-1.8L18 6.5'),
      DovoIconPath.stroke('M10 10.5v6M14 10.5v6'),
    ]),
    0xE117: DovoIconDrawing('favourite', [
      DovoIconPath.stroke('M12 3.6L14.41 9.28L20.56 9.82L15.9 13.87L17.29 19.88L12 16.7L6.71 19.88L8.1 13.87L3.44 9.82L9.59 9.28z'),
    ]),
    0xE118: DovoIconDrawing('favouriteFilled', [
      DovoIconPath.fill('M12 3.6L14.41 9.28L20.56 9.82L15.9 13.87L17.29 19.88L12 16.7L6.71 19.88L8.1 13.87L3.44 9.82L9.59 9.28z'),
      DovoIconPath.stroke('M12 3.6L14.41 9.28L20.56 9.82L15.9 13.87L17.29 19.88L12 16.7L6.71 19.88L8.1 13.87L3.44 9.82L9.59 9.28z'),
    ]),
    0xE119: DovoIconDrawing('info', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M12 11v5.5'),
      DovoIconPath.fill('M10.85 7.7a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE11A: DovoIconDrawing('error', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M12 7.5V13'),
      DovoIconPath.fill('M10.85 16.4a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE11B: DovoIconDrawing('warning', [
      DovoIconPath.stroke('M10.27 4.5a2 2 0 0 1 3.46 0l7.5 13a2 2 0 0 1-1.73 3H4.5a2 2 0 0 1-1.73-3z'),
      DovoIconPath.stroke('M12 9.5v4'),
      DovoIconPath.fill('M10.9 16.9a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE11C: DovoIconDrawing('checkCircle', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M8 12.3l2.7 2.7L16 9.6'),
    ]),
    0xE11D: DovoIconDrawing('removeCircle', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M8 12h8'),
    ]),
    0xE11E: DovoIconDrawing('check', [
      DovoIconPath.stroke('M5 12.5l4.5 4.5L19 7.5'),
    ]),
    0xE11F: DovoIconDrawing('rotateRight', [
      DovoIconPath.stroke('M20.5 12a8.5 8.5 0 1 1-2.49-6.01L20.5 8.5'),
      DovoIconPath.stroke('M20.5 4v4.5H16'),
    ]),
    0xE120: DovoIconDrawing('rotateLeft', [
      DovoIconPath.stroke('M3.5 12a8.5 8.5 0 1 0 2.49-6.01L3.5 8.5'),
      DovoIconPath.stroke('M3.5 4v4.5H8'),
    ]),
    0xE121: DovoIconDrawing('rotateUpsideDown', [
      DovoIconPath.stroke('M5.5 6v6.5a6.5 6.5 0 0 0 13 0V5.5'),
      DovoIconPath.stroke('M15.5 8.5l3-3 3 3'),
    ]),
    0xE122: DovoIconDrawing('zoomIn', [
      DovoIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DovoIconPath.stroke('M15.3 15.3 20 20M10.5 8v5M8 10.5h5'),
    ]),
    0xE123: DovoIconDrawing('zoomOut', [
      DovoIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DovoIconPath.stroke('M15.3 15.3 20 20M8 10.5h5'),
    ]),
    0xE124: DovoIconDrawing('search', [
      DovoIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DovoIconPath.stroke('M15.3 15.3 20 20'),
    ]),
    0xE125: DovoIconDrawing('filter', [
      DovoIconPath.stroke('M4 7h9.5M17.5 7H20M4 17h2.5M10.5 17H20'),
      DovoIconPath.stroke('M13.5 7a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM6.5 17a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
    ]),
    0xE126: DovoIconDrawing('filterOff', [
      DovoIconPath.stroke('M4 7h9.5M17.5 7H20M4 17h2.5M10.5 17H20'),
      DovoIconPath.stroke('M13.5 7a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM6.5 17a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE127: DovoIconDrawing('sort', [
      DovoIconPath.stroke('M4 7h16M7 12h10M10 17h4'),
    ]),
    0xE129: DovoIconDrawing('settings', [
      DovoIconPath.stroke('M10.11 4.95L10.61 2.7A9.4 9.4 0 0 1 13.39 2.7L13.89 4.95A7.3 7.3 0 0 1 15.65 5.68L17.59 4.44A9.4 9.4 0 0 1 19.56 6.41L18.32 8.35A7.3 7.3 0 0 1 19.05 10.11L21.3 10.61A9.4 9.4 0 0 1 21.3 13.39L19.05 13.89A7.3 7.3 0 0 1 18.32 15.65L19.56 17.59A9.4 9.4 0 0 1 17.59 19.56L15.65 18.32A7.3 7.3 0 0 1 13.89 19.05L13.39 21.3A9.4 9.4 0 0 1 10.61 21.3L10.11 19.05A7.3 7.3 0 0 1 8.35 18.32L6.41 19.56A9.4 9.4 0 0 1 4.44 17.59L5.68 15.65A7.3 7.3 0 0 1 4.95 13.89L2.7 13.39A9.4 9.4 0 0 1 2.7 10.61L4.95 10.11A7.3 7.3 0 0 1 5.68 8.35L4.44 6.41A9.4 9.4 0 0 1 6.41 4.44L8.35 5.68A7.3 7.3 0 0 1 10.11 4.95z'),
      DovoIconPath.stroke('M9 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
    ]),
    0xE12A: DovoIconDrawing('import', [
      DovoIconPath.stroke('M3.5 13.5V18a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-4.5M3.5 13.5H8l1.5 2.5h5l1.5-2.5h4.5'),
      DovoIconPath.stroke('M12 3.5v8M8.7 8.2 12 11.5l3.3-3.3'),
    ]),
    0xE12B: DovoIconDrawing('export', [
      DovoIconPath.stroke('M3.5 13.5V18a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-4.5M3.5 13.5H8l1.5 2.5h5l1.5-2.5h4.5'),
      DovoIconPath.stroke('M12 11.5v-8M8.7 6.8 12 3.5l3.3 3.3'),
    ]),
    0xE12C: DovoIconDrawing('download', [
      DovoIconPath.stroke('M12 4v11M7 10.5l5 5 5-5M5 20h14'),
    ]),
    0xE12D: DovoIconDrawing('upload', [
      DovoIconPath.stroke('M12 15V4M7 8.5l5-5 5 5M5 20h14'),
    ]),
    0xE12E: DovoIconDrawing('edit', [
      DovoIconPath.stroke('M4.5 19.5h3.8L19 8.8a2.4 2.4 0 0 0 0-3.4l-.4-.4a2.4 2.4 0 0 0-3.4 0L4.5 15.7z'),
      DovoIconPath.stroke('M14 6.2l3.8 3.8'),
    ]),
    0xE12F: DovoIconDrawing('editPhoto', [
      DovoIconPath.stroke('M4 20l9.3-9.3M15 9l1.5-1.5'),
      DovoIconPath.fill('M17.6 1.8Q17.6 4.4 20.2 4.4Q17.6 4.4 17.6 7Q17.6 4.4 15 4.4Q17.6 4.4 17.6 1.8zM19.8 10.3Q19.8 12 21.5 12Q19.8 12 19.8 13.7Q19.8 12 18.1 12Q19.8 12 19.8 10.3zM10.6 2.5Q10.6 4.2 12.3 4.2Q10.6 4.2 10.6 5.9Q10.6 4.2 8.9 4.2Q10.6 4.2 10.6 2.5z'),
    ]),
    0xE130: DovoIconDrawing('ai', [
      DovoIconPath.fill('M10 6.7Q10 13.5 16.8 13.5Q10 13.5 10 20.3Q10 13.5 3.2 13.5Q10 13.5 10 6.7zM18 2.6Q18 5.8 21.2 5.8Q18 5.8 18 9Q18 5.8 14.8 5.8Q18 5.8 18 2.6zM18.6 15Q18.6 17.2 20.8 17.2Q18.6 17.2 18.6 19.4Q18.6 17.2 16.4 17.2Q18.6 17.2 18.6 15z'),
    ]),
    0xE131: DovoIconDrawing('sign', [
      DovoIconPath.stroke('M3 20.5h18'),
      DovoIconPath.stroke('M4.5 16.5c1.6-3.4 3.2-8.5 4.8-8.5 1.2 0-.2 7 1.3 7 1.3 0 2.2-3.7 3.3-3.7.9 0 .6 2.7 1.6 2.7s1.7-1.4 3.5-1.4'),
    ]),
    0xE132: DovoIconDrawing('annotate', [
      DovoIconPath.stroke('M4 6h12M4 10.5h8M4 15h4'),
      DovoIconPath.stroke('M11.5 20.5h2.4l6.4-6.4a1.7 1.7 0 0 0-2.4-2.4l-6.4 6.4z'),
    ]),
    0xE133: DovoIconDrawing('pen', [
      DovoIconPath.stroke('M12 3.5 6.5 10l2.5 7h6l2.5-7zM12 3.5v6.5'),
      DovoIconPath.fill('M10.7 11.3a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
      DovoIconPath.stroke('M9 20.5h6'),
    ]),
    0xE134: DovoIconDrawing('highlighter', [
      DovoIconPath.stroke('M17.1 2.18L20.78 5.27L13.45 14L9.78 10.92zM9.78 10.92L13.45 14L10.76 15.66L8.61 13.86z'),
      DovoIconPath.fill('M8.61 13.86L10.76 15.66L8.83 17.17L7.45 16.02z'),
      DovoIconPath.stroke('M3 20.5h9'),
    ]),
    0xE135: DovoIconDrawing('textTool', [
      DovoIconPath.stroke('M5 7V5h14v2M12 5v14M9.5 19h5'),
    ]),
    0xE136: DovoIconDrawing('underline', [
      DovoIconPath.stroke('M7 4v6.5a5 5 0 0 0 10 0V4M5 20.5h14'),
    ]),
    0xE137: DovoIconDrawing('strikethrough', [
      DovoIconPath.stroke('M16.6 7.4C16 5.6 14.2 4.5 12 4.5c-2.7 0-4.5 1.4-4.5 3.4 0 1.5.9 2.5 2.8 3.1M4 12h16M8 16.6c.5 1.8 2.3 2.9 4.4 2.9 2.7 0 4.6-1.4 4.6-3.5 0-.8-.3-1.5-.8-2'),
    ]),
    0xE138: DovoIconDrawing('eraser', [
      DovoIconPath.stroke('M9.4 20 4.3 14.9a1.8 1.8 0 0 1 0-2.6l7.6-7.6a1.8 1.8 0 0 1 2.6 0l5.2 5.2a1.8 1.8 0 0 1 0 2.6L12.2 20z'),
      DovoIconPath.stroke('M8.3 8.3 16.1 16.1'),
      DovoIconPath.stroke('M12.2 20H19.5'),
    ]),
    0xE139: DovoIconDrawing('select', [
      DovoIconPath.stroke('M5.5 4.5l13 6-6 2-2 6zM12.5 12.5l6 6'),
    ]),
    0xE13A: DovoIconDrawing('merge', [
      DovoIconPath.stroke('M7 3.5v3.3a4 4 0 0 0 1.2 2.9l3.8 3.8v7M17 3.5v3.3a4 4 0 0 1-1.2 2.9l-2.2 2.2'),
      DovoIconPath.stroke('M8.5 17l3.5 3.5 3.5-3.5'),
    ]),
    0xE13B: DovoIconDrawing('split', [
      DovoIconPath.stroke('M12 20.5v-8.2L5.8 6.1M18.2 6.1l-4.5 4.5'),
      DovoIconPath.stroke('M5.5 10.5v-5h5M18.5 10.5v-5h-5'),
    ]),
    0xE13C: DovoIconDrawing('organise', [
      DovoIconPath.stroke('M5.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM15.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM5.5 13.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M17 13.5v7M13.5 17h7'),
    ]),
    0xE13D: DovoIconDrawing('grid', [
      DovoIconPath.stroke('M5.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM15.5 3.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM5.5 13.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2zM15.5 13.5h3a2 2 0 0 1 2 2v3a2 2 0 0 1 -2 2h-3a2 2 0 0 1 -2 -2v-3a2 2 0 0 1 2 -2z'),
    ]),
    0xE13E: DovoIconDrawing('compress', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M8.5 10.5l2.6 2.6M11.1 10.6v2.5H8.6M15.5 18l-2.6-2.6M12.9 17.9v-2.5h2.5'),
    ]),
    0xE13F: DovoIconDrawing('copy', [
      DovoIconPath.stroke('M6 7h6l4 4v8.5a2 2 0 0 1 -2 2H6a2 2 0 0 1 -2 -2V9a2 2 0 0 1 2 -2z'),
      DovoIconPath.fill('M12 7v3a1 1 0 0 0 1 1h3z'),
      DovoIconPath.stroke('M12 7v3a1 1 0 0 0 1 1h3z'),
      DovoIconPath.stroke('M9 7V4.5a2 2 0 0 1 2 -2h5l4 4v9a2 2 0 0 1 -2 2h-2'),
      DovoIconPath.fill('M16 2.5v3a1 1 0 0 0 1 1h3z'),
      DovoIconPath.stroke('M16 2.5v3a1 1 0 0 0 1 1h3z'),
    ]),
    0xE140: DovoIconDrawing('duplicate', [
      DovoIconPath.stroke('M11 8.5h7a2.5 2.5 0 0 1 2.5 2.5v7a2.5 2.5 0 0 1 -2.5 2.5h-7a2.5 2.5 0 0 1 -2.5 -2.5v-7a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M15.5 8.5V6A2.5 2.5 0 0 0 13 3.5H6A2.5 2.5 0 0 0 3.5 6v7A2.5 2.5 0 0 0 6 15.5h2.5'),
      DovoIconPath.stroke('M14.5 11.5v6M11.5 14.5h6'),
    ]),
    0xE141: DovoIconDrawing('paste', [
      DovoIconPath.stroke('M9 4.5H7a2 2 0 0 0-2 2V19a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V6.5a2 2 0 0 0-2-2h-2'),
      DovoIconPath.stroke('M9.5 3h5a1 1 0 0 1 1 1v1a1 1 0 0 1 -1 1h-5a1 1 0 0 1 -1 -1v-1a1 1 0 0 1 1 -1z'),
    ]),
    0xE143: DovoIconDrawing('openExternal', [
      DovoIconPath.stroke('M19 13.5V18a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h4.5'),
      DovoIconPath.stroke('M14 4h6v6M20 4l-8.5 8.5'),
    ]),
    0xE144: DovoIconDrawing('undo', [
      DovoIconPath.stroke('M9 14 4 9l5-5'),
      DovoIconPath.stroke('M4 9h10.5a5.5 5.5 0 0 1 0 11H11'),
    ]),
    0xE145: DovoIconDrawing('redo', [
      DovoIconPath.stroke('M15 14l5-5-5-5'),
      DovoIconPath.stroke('M20 9H9.5a5.5 5.5 0 0 0 0 11H13'),
    ]),
    0xE146: DovoIconDrawing('refresh', [
      DovoIconPath.stroke('M5.05 9.47A7.4 7.4 0 1 1 6.33 16.76'),
      DovoIconPath.fill('M4.27 19.27L4.27 14.31L9.17 15.16z'),
    ]),
    0xE147: DovoIconDrawing('reset', [
      DovoIconPath.stroke('M4 12a8 8 0 1 0 2.34-5.66L4 8.5'),
      DovoIconPath.stroke('M4 4v4.5h4.5'),
      DovoIconPath.fill('M10.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
    ]),
    0xE148: DovoIconDrawing('history', [
      DovoIconPath.stroke('M4 12a8 8 0 1 0 2.34-5.66L4 8.5'),
      DovoIconPath.stroke('M4 4v4.5h4.5'),
      DovoIconPath.stroke('M12 8v4.3l2.8 1.8'),
    ]),
    0xE149: DovoIconDrawing('dragHandle', [
      DovoIconPath.fill('M7.5 5.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM13.5 5.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM7.5 12a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM13.5 12a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM7.5 18.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0zM13.5 18.5a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0z'),
    ]),
    0xE14A: DovoIconDrawing('selectAll', [
      DovoIconPath.stroke('M7 3.5h10a3.5 3.5 0 0 1 3.5 3.5v10a3.5 3.5 0 0 1 -3.5 3.5h-10a3.5 3.5 0 0 1 -3.5 -3.5v-10a3.5 3.5 0 0 1 3.5 -3.5z'),
      DovoIconPath.stroke('M8 12.3l2.8 2.8L16 9.6'),
    ]),
    0xE14B: DovoIconDrawing('deselect', [
      DovoIconPath.stroke('M3.5 8V7a3.5 3.5 0 0 1 3.5-3.5h1M16 3.5h1A3.5 3.5 0 0 1 20.5 7v1M20.5 16v1a3.5 3.5 0 0 1-3.5 3.5h-1M8 20.5H7A3.5 3.5 0 0 1 3.5 17v-1M10.5 3.5h3M20.5 10.5v3M13.5 20.5h-3M3.5 13.5v-3'),
    ]),
    0xE14C: DovoIconDrawing('contents', [
      DovoIconPath.stroke('M9 6h11M9 12h11M9 18h11'),
      DovoIconPath.fill('M3.5 6a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0zM3.5 12a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0zM3.5 18a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
    ]),
    0xE14D: DovoIconDrawing('fitPage', [
      DovoIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5'),
      DovoIconPath.stroke('M9.5 8.5h5a1.5 1.5 0 0 1 1.5 1.5v4a1.5 1.5 0 0 1 -1.5 1.5h-5a1.5 1.5 0 0 1 -1.5 -1.5v-4a1.5 1.5 0 0 1 1.5 -1.5z'),
    ]),
    0xE14E: DovoIconDrawing('preview', [
      DovoIconPath.stroke('M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z'),
      DovoIconPath.stroke('M9 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
    ]),
    0xE14F: DovoIconDrawing('fileAdd', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M12 11.5v6M9 14.5h6'),
    ]),
    0xE150: DovoIconDrawing('fileReplace', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M8.5 12.8h7l-2-2M15.5 17h-7l2 2'),
    ]),
    0xE151: DovoIconDrawing('clean', [
      DovoIconPath.stroke('M17.25 2.91L12.75 10.7'),
      DovoIconPath.stroke('M9.81 9L15.69 12.4L12.25 21.96L3.25 16.76z'),
      DovoIconPath.stroke('M9.19 13.27L5.94 18.09M10.75 14.17L7.85 19.19M12.31 15.07L9.76 20.29'),
    ]),
    0xE152: DovoIconDrawing('eyedropper', [
      DovoIconPath.fill('M17.52 3.37L20.63 6.48L17.09 10.02L13.98 6.91z'),
      DovoIconPath.stroke('M17.52 3.37L20.63 6.48L17.09 10.02L13.98 6.91z'),
      DovoIconPath.stroke('M12.57 5.49L18.51 11.43'),
      DovoIconPath.stroke('M14.55 7.47L7.47 14.55L5.99 18.01L9.45 16.53L16.53 9.45'),
    ]),
    0xE153: DovoIconDrawing('editVideo', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v2.5M11.5 19h-6a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3'),
      DovoIconPath.fill('M8.8 9.3v5.4L13.3 12z'),
      DovoIconPath.stroke('M8.8 9.3v5.4L13.3 12z'),
      DovoIconPath.erase('M22.03 12.97L14.53 20.47', width: 6.2),
      DovoIconPath.fill('M21.32 10.99L24.01 13.68L17.22 20.47L14.53 17.78z'),
      DovoIconPath.fill('M14.25 18.07L16.93 20.75L13.4 21.6z'),
      DovoIconPath.fill('M22.45 9.86L25.14 12.55L24.43 13.26L21.74 10.57z'),
    ]),
    0xE200: DovoIconDrawing('playbackSpeed', [
      DovoIconPath.stroke('M6.34 17.66A8 8 0 1 1 17.66 17.66'),
      DovoIconPath.fill('M10.4 9.3v5.4l4.4-2.7z'),
      DovoIconPath.stroke('M10.4 9.3v5.4l4.4-2.7z'),
    ]),
    0xE201: DovoIconDrawing('subtitles', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6.5 12.5h3M12.5 12.5h5M6.5 15.5h7M16.5 15.5h1'),
    ]),
    0xE202: DovoIconDrawing('subtitlesOff', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6.5 12.5h3M12.5 12.5h5M6.5 15.5h7M16.5 15.5h1'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE205: DovoIconDrawing('frameBack', [
      DovoIconPath.stroke('M14.3 6.5h4.4a1.8 1.8 0 0 1 1.8 1.8v7.4a1.8 1.8 0 0 1 -1.8 1.8h-4.4a1.8 1.8 0 0 1 -1.8 -1.8v-7.4a1.8 1.8 0 0 1 1.8 -1.8z'),
      DovoIconPath.fill('M9.5 8.5v7L4.2 12z'),
      DovoIconPath.stroke('M9.5 8.5v7L4.2 12z'),
    ]),
    0xE206: DovoIconDrawing('frameForward', [
      DovoIconPath.stroke('M5.3 6.5h4.4a1.8 1.8 0 0 1 1.8 1.8v7.4a1.8 1.8 0 0 1 -1.8 1.8h-4.4a1.8 1.8 0 0 1 -1.8 -1.8v-7.4a1.8 1.8 0 0 1 1.8 -1.8z'),
      DovoIconPath.fill('M14.5 8.5v7l5.3-3.5z'),
      DovoIconPath.stroke('M14.5 8.5v7l5.3-3.5z'),
    ]),
    0xE207: DovoIconDrawing('lock', [
      DovoIconPath.stroke('M7 10.5h10a2.5 2.5 0 0 1 2.5 2.5v5.5a2.5 2.5 0 0 1 -2.5 2.5h-10a2.5 2.5 0 0 1 -2.5 -2.5v-5.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M8 10.5V7.5a4 4 0 0 1 8 0v3'),
      DovoIconPath.fill('M10.6 15.7a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE208: DovoIconDrawing('unlock', [
      DovoIconPath.stroke('M7 10.5h10a2.5 2.5 0 0 1 2.5 2.5v5.5a2.5 2.5 0 0 1 -2.5 2.5h-10a2.5 2.5 0 0 1 -2.5 -2.5v-5.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M8 10.5V7.5a4 4 0 0 1 7.75-1.4'),
      DovoIconPath.fill('M10.6 15.7a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE209: DovoIconDrawing('pip', [
      DovoIconPath.stroke('M5.5 4.5h13a3 3 0 0 1 3 3v9a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-9a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M13.3 11.5h4.4a1.3 1.3 0 0 1 1.3 1.3v2.9a1.3 1.3 0 0 1 -1.3 1.3h-4.4a1.3 1.3 0 0 1 -1.3 -1.3v-2.9a1.3 1.3 0 0 1 1.3 -1.3z'),
    ]),
    0xE20A: DovoIconDrawing('airplay', [
      DovoIconPath.stroke('M6.3 17.8H5.6A2.8 2.8 0 0 1 2.8 15V7A2.8 2.8 0 0 1 5.6 4.2h12.8A2.8 2.8 0 0 1 21.2 7v8a2.8 2.8 0 0 1-2.8 2.8H17.7'),
      DovoIconPath.fill('M12 14.6 15.4 19.8H8.6z'),
      DovoIconPath.stroke('M12 14.6 15.4 19.8H8.6z'),
    ]),
    0xE20B: DovoIconDrawing('brightnessLow', [
      DovoIconPath.stroke('M8.4 12a3.6 3.6 0 1 0 7.2 0a3.6 3.6 0 1 0 -7.2 0z'),
      DovoIconPath.fill('M18.25 12a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM16.11 17.16a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM10.95 19.3a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM5.79 17.16a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM3.65 12a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM5.79 6.84a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM10.95 4.7a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0zM16.11 6.84a1.05 1.05 0 1 0 2.1 0a1.05 1.05 0 1 0 -2.1 0z'),
    ]),
    0xE20C: DovoIconDrawing('brightnessHigh', [
      DovoIconPath.stroke('M8 12a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DovoIconPath.stroke('M19 12L21.2 12M16.95 16.95L18.51 18.51M12 19L12 21.2M7.05 16.95L5.49 18.51M5 12L2.8 12M7.05 7.05L5.49 5.49M12 5L12 2.8M16.95 7.05L18.51 5.49'),
    ]),
    0xE20D: DovoIconDrawing('volumeMuted', [
      DovoIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
      DovoIconPath.stroke('M16.5 9.5l5 5M21.5 9.5l-5 5'),
    ]),
    0xE20E: DovoIconDrawing('volumeNone', [
      DovoIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
    ]),
    0xE20F: DovoIconDrawing('volumeLow', [
      DovoIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
      DovoIconPath.stroke('M16 9a4.2 4.2 0 0 1 0 6'),
    ]),
    0xE210: DovoIconDrawing('volumeHigh', [
      DovoIconPath.stroke('M3.5 9.8v4.4a1.3 1.3 0 0 0 1.3 1.3h2.7l4.3 3.8a.8.8 0 0 0 1.3-.6V5.3a.8.8 0 0 0-1.3-.6L7.5 8.5H4.8a1.3 1.3 0 0 0-1.3 1.3z'),
      DovoIconPath.stroke('M16 9a4.2 4.2 0 0 1 0 6M18.8 6.2a8.2 8.2 0 0 1 0 11.6'),
    ]),
    0xE211: DovoIconDrawing('fullscreen', [
      DovoIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5'),
    ]),
    0xE212: DovoIconDrawing('fullscreenExit', [
      DovoIconPath.stroke('M8.5 4v2.5a2 2 0 0 1-2 2H4M20 8.5h-2.5a2 2 0 0 1-2-2V4M15.5 20v-2.5a2 2 0 0 1 2-2H20M4 15.5h2.5a2 2 0 0 1 2 2V20'),
    ]),
    0xE213: DovoIconDrawing('orientation', [
      DovoIconPath.stroke('M20 12a8 8 0 1 1-2.35-5.65M19.9 3.9v3.2h-3.2'),
    ]),
    0xE214: DovoIconDrawing('headphones', [
      DovoIconPath.stroke('M3.5 17v-4.5a8.5 8.5 0 0 1 17 0V17'),
      DovoIconPath.stroke('M3.5 14.5H6a2 2 0 0 1 2 2V19a2 2 0 0 1-2 2h-.5a2 2 0 0 1-2-2zM20.5 14.5H18a2 2 0 0 0-2 2V19a2 2 0 0 0 2 2h.5a2 2 0 0 0 2-2z'),
    ]),
    0xE215: DovoIconDrawing('equalizer', [
      DovoIconPath.stroke('M4 10v4M8 6.5v11M12 3.5v17M16 8v8M20 10.5v3'),
    ]),
    0xE216: DovoIconDrawing('colour', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.fill('M12 3a9 9 0 0 0 0 18z'),
    ]),
    0xE218: DovoIconDrawing('keyboard', [
      DovoIconPath.stroke('M5 6h14a2.5 2.5 0 0 1 2.5 2.5v7a2.5 2.5 0 0 1 -2.5 2.5h-14a2.5 2.5 0 0 1 -2.5 -2.5v-7a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.fill('M5.5 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM8.83 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM12.17 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM15.5 10a1 1 0 1 0 2 0a1 1 0 1 0 -2 0z'),
      DovoIconPath.stroke('M8 14.3h8'),
    ]),
    0xE219: DovoIconDrawing('adjust', [
      DovoIconPath.stroke('M6 4v4M6 12v8M12 4v10M12 18v2M18 4v2M18 10v10'),
      DovoIconPath.stroke('M4 10a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM10 16a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM16 8a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
    ]),
    0xE21A: DovoIconDrawing('waveform', [
      DovoIconPath.stroke('M5 5h14a2.5 2.5 0 0 1 2.5 2.5v9a2.5 2.5 0 0 1 -2.5 2.5h-14a2.5 2.5 0 0 1 -2.5 -2.5v-9a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M7 11v2M9.7 9v6M12.4 10.2v3.6M15.1 8.5v7M17.4 11v2'),
    ]),
    0xE21B: DovoIconDrawing('audioSubtitles', [
      DovoIconPath.stroke('M6 3.5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3h-6.5L7.5 21v-3.5H6a3 3 0 0 1-3-3v-8a3 3 0 0 1 3-3z'),
      DovoIconPath.stroke('M7 9.5h3M13 9.5h4M7 13h6.5M16.5 13h.5'),
    ]),
    0xE300: DovoIconDrawing('speedTest', [
      DovoIconPath.stroke('M4.3 18.5a8.5 8.5 0 1 1 15.4 0'),
      DovoIconPath.stroke('M12 14.9l3.6-4.4'),
      DovoIconPath.fill('M10.3 14.9a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z'),
    ]),
    0xE301: DovoIconDrawing('storage', [
      DovoIconPath.stroke('M5.7 3.5h12.6a2.2 2.2 0 0 1 2.2 2.2v3.1a2.2 2.2 0 0 1 -2.2 2.2h-12.6a2.2 2.2 0 0 1 -2.2 -2.2v-3.1a2.2 2.2 0 0 1 2.2 -2.2zM5.7 13h12.6a2.2 2.2 0 0 1 2.2 2.2v3.1a2.2 2.2 0 0 1 -2.2 2.2h-12.6a2.2 2.2 0 0 1 -2.2 -2.2v-3.1a2.2 2.2 0 0 1 2.2 -2.2z'),
      DovoIconPath.fill('M6.4 7.25a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0zM6.4 16.75a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE302: DovoIconDrawing('network', [
      DovoIconPath.stroke('M2.5 9.3a13.5 13.5 0 0 1 19 0M5.5 12.6a9 9 0 0 1 13 0M8.6 15.8a4.6 4.6 0 0 1 6.8 0'),
      DovoIconPath.fill('M10.6 19.2a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE303: DovoIconDrawing('networkOff', [
      DovoIconPath.stroke('M2.5 9.3a13.5 13.5 0 0 1 19 0M5.5 12.6a9 9 0 0 1 13 0M8.6 15.8a4.6 4.6 0 0 1 6.8 0'),
      DovoIconPath.fill('M10.6 19.2a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE304: DovoIconDrawing('cloudOff', [
      DovoIconPath.stroke('M7 18.5a4.5 4.5 0 0 1-.4-9A6 6 0 0 1 18 10.8a3.9 3.9 0 0 1-.5 7.7z'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE305: DovoIconDrawing('profile', [
      DovoIconPath.stroke('M8 8a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DovoIconPath.stroke('M4.5 20.5a7.5 7.5 0 0 1 15 0'),
    ]),
    0xE306: DovoIconDrawing('personRemove', [
      DovoIconPath.stroke('M6.2 8a3.8 3.8 0 1 0 7.6 0a3.8 3.8 0 1 0 -7.6 0z'),
      DovoIconPath.stroke('M3 20.5a7 7 0 0 1 14 0'),
      DovoIconPath.stroke('M16.5 10h5'),
    ]),
    0xE307: DovoIconDrawing('privacy', [
      DovoIconPath.stroke('M12 3 4.5 5.8v5.7c0 4.5 3.1 8.2 7.5 9.5 4.4-1.3 7.5-5 7.5-9.5V5.8z'),
      DovoIconPath.stroke('M9 12.2l2.2 2.2 3.8-4'),
    ]),
    0xE308: DovoIconDrawing('help', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M9.5 9.4a2.6 2.6 0 0 1 5.1.8c0 1.7-2.6 2.1-2.6 3.7'),
      DovoIconPath.fill('M10.85 16.9a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE309: DovoIconDrawing('licences', [
      DovoIconPath.stroke('M11 17H6a2.5 2.5 0 0 1-2.5-2.5v-8A2.5 2.5 0 0 1 6 4h12a2.5 2.5 0 0 1 2.5 2.5v4'),
      DovoIconPath.stroke('M7 8h10M7 11.5h5'),
      DovoIconPath.stroke('M13.7 14.5a2.8 2.8 0 1 0 5.6 0a2.8 2.8 0 1 0 -5.6 0z'),
      DovoIconPath.stroke('M14.8 16.8v4.2l1.7-1 1.7 1v-4.2'),
    ]),
    0xE30A: DovoIconDrawing('legal', [
      DovoIconPath.stroke('M12 5v15M8 20h8M5 7.5h14'),
      DovoIconPath.stroke('M5 7.5 2.5 13.5a2.5 2.5 0 0 0 5 0zM19 7.5l-2.5 6a2.5 2.5 0 0 0 5 0z'),
      DovoIconPath.fill('M10.6 4.3a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE30B: DovoIconDrawing('mail', [
      DovoIconPath.stroke('M5.5 5h13a2.5 2.5 0 0 1 2.5 2.5v9a2.5 2.5 0 0 1 -2.5 2.5h-13a2.5 2.5 0 0 1 -2.5 -2.5v-9a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M3.6 7.3 12 13.2l8.4-5.9'),
    ]),
    0xE30C: DovoIconDrawing('phone', [
      DovoIconPath.stroke('M8.5 3.8 6.6 3.5A2 2 0 0 0 4.5 5c-.6 3.8.9 7.6 3.7 10.5 2.8 2.9 6.6 4.4 10.4 3.9a2 2 0 0 0 1.6-2.1l-.3-1.9a1.5 1.5 0 0 0-1.1-1.2l-2.6-.7a1.5 1.5 0 0 0-1.5.5l-1.2 1.3a10.5 10.5 0 0 1-5.4-5.4l1.3-1.2a1.5 1.5 0 0 0 .5-1.5l-.7-2.6A1.5 1.5 0 0 0 8.5 3.8z'),
    ]),
    0xE30D: DovoIconDrawing('calendar', [
      DovoIconPath.stroke('M6 5h12a2.5 2.5 0 0 1 2.5 2.5v10.5a2.5 2.5 0 0 1 -2.5 2.5h-12a2.5 2.5 0 0 1 -2.5 -2.5v-10.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M3.5 10h17M8 3v4M16 3v4'),
      DovoIconPath.fill('M7 14a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM11 14a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM15 14a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM7 17.2a1 1 0 1 0 2 0a1 1 0 1 0 -2 0zM11 17.2a1 1 0 1 0 2 0a1 1 0 1 0 -2 0z'),
    ]),
    0xE30E: DovoIconDrawing('birthday', [
      DovoIconPath.stroke('M3.5 20.5h17M5.5 20.5v-7a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v7'),
      DovoIconPath.stroke('M5.5 15.6c1.1 0 1.6-1 2.8-1s1.6 1 2.8 1 1.6-1 2.8-1 1.6 1 2.8 1 1.2-.5 1.8-.8M12 11.5V8.8'),
      DovoIconPath.fill('M12 3.5c1 1.2 1.4 2 1.4 2.7a1.4 1.4 0 0 1-2.8 0c0-.7.4-1.5 1.4-2.7z'),
    ]),
    0xE30F: DovoIconDrawing('touch', [
      DovoIconPath.fill('M9.4 12a2.6 2.6 0 1 0 5.2 0a2.6 2.6 0 1 0 -5.2 0z'),
      DovoIconPath.stroke('M6 12a6 6 0 1 0 12 0a6 6 0 1 0 -12 0z'),
      DovoIconPath.stroke('M5 5.8A9.5 9.5 0 0 1 19 5.8M5 18.2a9.5 9.5 0 0 0 14 0'),
    ]),
    0xE310: DovoIconDrawing('dataUsage', [
      DovoIconPath.stroke('M3.5 12a8.5 8.5 0 1 0 17 0a8.5 8.5 0 1 0 -17 0z'),
      DovoIconPath.fill('M12 12V3.5a8.5 8.5 0 0 1 8.5 8.5z'),
    ]),
    0xE312: DovoIconDrawing('latency', [
      DovoIconPath.stroke('M4.5 13.5a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0 -15 0z'),
      DovoIconPath.stroke('M12 13.5V10M10 2.5h4M12 2.5V6M18.2 7.3l1.3-1.3'),
    ]),
    0xE313: DovoIconDrawing('jitter', [
      DovoIconPath.stroke('M3 12c1.5-3.6 3-3.6 4.5 0s3 3.6 4.5 0 3-3.6 4.5 0 3 3.6 4.5 0'),
    ]),
    0xE314: DovoIconDrawing('signal', [
      DovoIconPath.stroke('M5 19v-2.5M9.7 19v-6M14.3 19V9.5M19 19V5'),
    ]),
    0xE315: DovoIconDrawing('route', [
      DovoIconPath.stroke('M3.8 18a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0zM15.8 6a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0z'),
      DovoIconPath.stroke('M8.2 18H15a3 3 0 0 0 0-6H9a3 3 0 0 1 0-6h6.8'),
    ]),
    0xE316: DovoIconDrawing('checklist', [
      DovoIconPath.stroke('M4 7l1.8 1.8L9.2 5.5M4 15l1.8 1.8 3.4-3.3'),
      DovoIconPath.stroke('M12.5 7.2H20M12.5 15.2H20'),
    ]),
    0xE317: DovoIconDrawing('mediaInfo', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M12 11.3v4.2'),
      DovoIconPath.fill('M10.9 8.7a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE318: DovoIconDrawing('clock', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.stroke('M12 7v5l3.2 2'),
    ]),
    0xE319: DovoIconDrawing('qualitySd', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M10.2 9.9C9.9 9.3 9.2 9 8.3 9 7.2 9 6.5 9.6 6.5 10.5c0 1.9 3.8 1.1 3.8 3 0 .9-.8 1.5-1.9 1.5-.9 0-1.6-.4-2-1'),
      DovoIconPath.stroke('M13.3 9v6h1.4a3 3 0 0 0 0-6z'),
    ]),
    0xE31A: DovoIconDrawing('qualityHd', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6.5 9v6M10 9v6M6.5 12H10'),
      DovoIconPath.stroke('M13.3 9v6h1.4a3 3 0 0 0 0-6z'),
    ]),
    0xE31B: DovoIconDrawing('quality4k', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M9.8 15V9L6 13.3h4.8'),
      DovoIconPath.stroke('M13.5 9v6M17.6 9l-4.1 3.5M15.3 11l2.5 4'),
    ]),
    0xE31C: DovoIconDrawing('qualityHigh', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6 9v6M9.5 9v6M6 12h3.5'),
      DovoIconPath.stroke('M12.5 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
      DovoIconPath.stroke('M16.6 14l1.8 1.8'),
    ]),
    0xE31D: DovoIconDrawing('model', [
      DovoIconPath.stroke('M8 6h8a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-8a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M10 2.8v3.2M14 2.8v3.2M10 18v3.2M14 18v3.2M2.8 10h3.2M2.8 14h3.2M18 10h3.2M18 14h3.2'),
      DovoIconPath.fill('M10 10h4v4h-4z'),
    ]),
    0xE31E: DovoIconDrawing('location', [
      DovoIconPath.stroke('M12 21c-3.6-3.9-6.5-7.4-6.5-11a6.5 6.5 0 0 1 13 0c0 3.6-2.9 7.1-6.5 11z'),
      DovoIconPath.fill('M9.8 10a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0z'),
    ]),
    0xE31F: DovoIconDrawing('speaker', [
      DovoIconPath.stroke('M7.5 3h9a2.5 2.5 0 0 1 2.5 2.5v13a2.5 2.5 0 0 1-2.5 2.5h-9A2.5 2.5 0 0 1 5 18.5v-13A2.5 2.5 0 0 1 7.5 3z'),
      DovoIconPath.stroke('M8.5 14.5a3.5 3.5 0 1 0 7 0a3.5 3.5 0 1 0-7 0z'),
      DovoIconPath.fill('M10.7 7.6a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0-2.6 0z'),
    ]),
    0xE320: DovoIconDrawing('water', [
      DovoIconPath.stroke('M12 3.5c-2.9 3.6-5.5 6.8-5.5 10a5.5 5.5 0 0 0 11 0c0-3.2-2.6-6.4-5.5-10z'),
      DovoIconPath.stroke('M9.6 14a2.5 2.5 0 0 0 2.1 2.4'),
    ]),
    0xE321: DovoIconDrawing('dust', [
      DovoIconPath.stroke('M3.5 8.5a5 5 0 0 1 0 7M7 5a10 10 0 0 1 0 14'),
      DovoIconPath.fill('M12.4 7a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0-3.6 0z'),
      DovoIconPath.fill('M17.8 12a2.1 2.1 0 1 0 4.2 0a2.1 2.1 0 1 0-4.2 0z'),
      DovoIconPath.fill('M12.6 17a1.6 1.6 0 1 0 3.2 0a1.6 1.6 0 1 0-3.2 0z'),
    ]),
    0xE322: DovoIconDrawing('deepClean', [
      DovoIconPath.stroke('M9.5 6c-2.3 2.9-4.5 5.4-4.5 8a4.5 4.5 0 0 0 9 0c0-2.6-2.2-5.1-4.5-8z'),
      DovoIconPath.fill('M17.5 2.8l.9 2.8 2.8.9-2.8.9-.9 2.8-.9-2.8-2.8-.9 2.8-.9z'),
      DovoIconPath.fill('M18.5 13l.5 1.5 1.5.5-1.5.5-.5 1.5-.5-1.5-1.5-.5 1.5-.5z'),
    ]),
    0xE323: DovoIconDrawing('earpiece', [
      DovoIconPath.stroke('M8.5 2.5h7A2.5 2.5 0 0 1 18 5v14a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 6 19V5a2.5 2.5 0 0 1 2.5-2.5z'),
      DovoIconPath.stroke('M10.5 5.6h3'),
    ]),
    0xE324: DovoIconDrawing('stereo', [
      DovoIconPath.stroke('M4.5 5h4a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2zM15.5 5h4a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2z'),
      DovoIconPath.stroke('M4.3 14a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0-4.4 0zM15.3 14a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0-4.4 0z'),
      DovoIconPath.fill('M5.6 8.6a.9.9 0 1 0 1.8 0a.9.9 0 1 0-1.8 0zM16.6 8.6a.9.9 0 1 0 1.8 0a.9.9 0 1 0-1.8 0z'),
    ]),
    0xE325: DovoIconDrawing('sweep', [
      DovoIconPath.stroke('M3 12q2.25-10 4.5 0q2 10 4 0q1.75-10 3.5 0q1.5 10 3 0q1.25-10 2.5 0'),
    ]),
    0xE326: DovoIconDrawing('tone', [
      DovoIconPath.stroke('M3 12c1.6-5.3 4.4-5.3 6 0s4.4 5.3 6 0 4.4-5.3 6 0'),
    ]),
    0xE327: DovoIconDrawing('response', [
      DovoIconPath.stroke('M4 4v14.5A1.5 1.5 0 0 0 5.5 20H20'),
      DovoIconPath.stroke('M7.5 15.5c1.5-3.5 3-5.5 4.5-5.5s2.5 2.5 4 2.5 2.5-3 3.5-5'),
    ]),
    0xE400: DovoIconDrawing('keyframe', [
      DovoIconPath.stroke('M10.6 4.4a2 2 0 0 1 2.8 0l6.2 6.2a2 2 0 0 1 0 2.8l-6.2 6.2a2 2 0 0 1 -2.8 0l-6.2 -6.2a2 2 0 0 1 0 -2.8z'),
    ]),
    0xE401: DovoIconDrawing('keyframeFilled', [
      DovoIconPath.fill('M10.6 4.4a2 2 0 0 1 2.8 0l6.2 6.2a2 2 0 0 1 0 2.8l-6.2 6.2a2 2 0 0 1 -2.8 0l-6.2 -6.2a2 2 0 0 1 0 -2.8z'),
      DovoIconPath.stroke('M10.6 4.4a2 2 0 0 1 2.8 0l6.2 6.2a2 2 0 0 1 0 2.8l-6.2 6.2a2 2 0 0 1 -2.8 0l-6.2 -6.2a2 2 0 0 1 0 -2.8z'),
    ]),
    0xE402: DovoIconDrawing('marker', [
      DovoIconPath.stroke('M8 3.5h8a2 2 0 0 1 2 2v14.1a.8.8 0 0 1 -1.3.6L12 16.5l-4.7 3.7a.8.8 0 0 1 -1.3 -.6V5.5a2 2 0 0 1 2 -2z'),
    ]),
    0xE403: DovoIconDrawing('markerAdd', [
      DovoIconPath.stroke('M8 3.5h8a2 2 0 0 1 2 2v14.1a.8.8 0 0 1 -1.3.6L12 16.5l-4.7 3.7a.8.8 0 0 1 -1.3 -.6V5.5a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M12 7.2v4.6M9.7 9.5h4.6'),
    ]),
    0xE404: DovoIconDrawing('markerRemove', [
      DovoIconPath.stroke('M8 3.5h8a2 2 0 0 1 2 2v14.1a.8.8 0 0 1 -1.3.6L12 16.5l-4.7 3.7a.8.8 0 0 1 -1.3 -.6V5.5a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M9.7 9.5h4.6'),
    ]),
    0xE405: DovoIconDrawing('cut', [
      DovoIconPath.stroke('M4.2 17.2a2.6 2.6 0 1 0 5.2 0a2.6 2.6 0 1 0 -5.2 0zM14.6 17.2a2.6 2.6 0 1 0 5.2 0a2.6 2.6 0 1 0 -5.2 0z'),
      DovoIconPath.stroke('M8.6 14.9 16.6 3.8M15.4 14.9 7.4 3.8'),
    ]),
    0xE406: DovoIconDrawing('crop', [
      DovoIconPath.stroke('M7 3.5v12a1.5 1.5 0 0 0 1.5 1.5h12M3.5 7h12a1.5 1.5 0 0 1 1.5 1.5v12'),
    ]),
    0xE407: DovoIconDrawing('flip', [
      DovoIconPath.fill('M8.6 6.3v11.4H3.2z'),
      DovoIconPath.stroke('M8.6 6.3v11.4H3.2z'),
      DovoIconPath.stroke('M15.4 6.3v11.4h5.4z'),
      DovoIconPath.stroke('M12 3.6v1.2M12 8.8v1.2M12 14v1.2M12 19.2v1.2'),
    ]),
    0xE408: DovoIconDrawing('transform', [
      DovoIconPath.stroke('M12 3.5v17M3.5 12h17'),
      DovoIconPath.stroke('M9.5 6 12 3.5 14.5 6M9.5 18 12 20.5 14.5 18M6 9.5 3.5 12 6 14.5M18 9.5 20.5 12 18 14.5'),
    ]),
    0xE409: DovoIconDrawing('snap', [
      DovoIconPath.stroke('M5 4.5h4v8a3 3 0 0 0 6 0v-8h4v8a7 7 0 0 1 -14 0z'),
      DovoIconPath.fill('M5 4.5h4v3H5zM15 4.5h4v3h-4z'),
      DovoIconPath.stroke('M5 7.5h4M15 7.5h4'),
    ]),
    0xE40A: DovoIconDrawing('height', [
      DovoIconPath.stroke('M6 3.5h12M6 20.5h12'),
      DovoIconPath.stroke('M12 7.2v9.6M9.5 9.7 12 7.2l2.5 2.5M9.5 14.3 12 16.8l2.5-2.5'),
    ]),
    0xE40B: DovoIconDrawing('editPrev', [
      DovoIconPath.stroke('M5 5v14'),
      DovoIconPath.stroke('M19 12H9.2M13.2 8 9.2 12l4 4'),
    ]),
    0xE40C: DovoIconDrawing('editNext', [
      DovoIconPath.stroke('M19 5v14'),
      DovoIconPath.stroke('M5 12h9.8M10.8 8l4 4-4 4'),
    ]),
    0xE40D: DovoIconDrawing('jumpTo', [
      DovoIconPath.stroke('M5.5 12a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DovoIconPath.stroke('M12 3v4M12 17v4M3 12h4M17 12h4'),
      DovoIconPath.fill('M10.5 12a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0 -3 0z'),
    ]),
    0xE40E: DovoIconDrawing('centre', [
      DovoIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5'),
      DovoIconPath.fill('M9.6 12a2.4 2.4 0 1 0 4.8 0a2.4 2.4 0 1 0 -4.8 0z'),
    ]),
    0xE40F: DovoIconDrawing('zoomFit', [
      DovoIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5'),
      DovoIconPath.stroke('M7.7 12h8.6M10 9.7 7.7 12l2.3 2.3M14 9.7l2.3 2.3-2.3 2.3'),
    ]),
    0xE410: DovoIconDrawing('gapDelete', [
      DovoIconPath.stroke('M3.5 11.5v4a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-4'),
      DovoIconPath.stroke('M9.6 6.2l4.8 4.8M14.4 6.2l-4.8 4.8'),
    ]),
    0xE411: DovoIconDrawing('trackMove', [
      DovoIconPath.fill('M5 3.75h14a1.25 1.25 0 0 1 0 2.5H5a1.25 1.25 0 0 1 0-2.5zM5 17.75h14a1.25 1.25 0 0 1 0 2.5H5a1.25 1.25 0 0 1 0-2.5z'),
      DovoIconPath.stroke('M12 8.8v6.4M9.6 12.8 12 15.2l2.4-2.4'),
    ]),
    0xE412: DovoIconDrawing('applyAll', [
      DovoIconPath.stroke('M2.5 12.5l4.3 4.3 9-9'),
      DovoIconPath.erase('M8 12.5l4.3 4.3 9-9'),
      DovoIconPath.stroke('M8 12.5l4.3 4.3 9-9'),
    ]),
    0xE413: DovoIconDrawing('freeze', [
      DovoIconPath.stroke('M12 3.5L12 20.5M19.36 7.75L4.64 16.25M19.36 16.25L4.64 7.75'),
      DovoIconPath.stroke('M14.3 4.1L12 6.4L9.7 4.1M19.99 10.04L16.85 9.2L17.69 6.06M17.69 17.94L16.85 14.8L19.99 13.96M9.7 19.9L12 17.6L14.3 19.9M4.01 13.96L7.15 14.8L6.31 17.94M6.31 6.06L7.15 9.2L4.01 10.04'),
    ]),
    0xE414: DovoIconDrawing('reverse', [
      DovoIconPath.fill('M16 5.6v12.8L5.6 12z'),
      DovoIconPath.stroke('M16 5.6v12.8L5.6 12z'),
    ]),
    0xE415: DovoIconDrawing('ramp', [
      DovoIconPath.stroke('M5.5 18C12 18 12 6 18.5 6'),
      DovoIconPath.fill('M3.5 18a2 2 0 1 0 4 0a2 2 0 1 0 -4 0zM16.5 6a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z'),
    ]),
    0xE416: DovoIconDrawing('detach', [
      DovoIconPath.stroke('M3.5 12h5c3 0 3.5-5 7-5h5M8.5 12c3 0 3.5 5 7 5h5'),
    ]),
    0xE417: DovoIconDrawing('pending', [
      DovoIconPath.stroke('M6 3.5h12M6 20.5h12'),
      DovoIconPath.stroke('M7.5 3.5V6c0 2 1.3 3.6 4.5 6s4.5 4 4.5 6v2.5M16.5 3.5V6c0 2-1.3 3.6-4.5 6s-4.5 4-4.5 6v2.5'),
    ]),
    0xE418: DovoIconDrawing('tasks', [
      DovoIconPath.stroke('M8.5 4.5H7a2 2 0 0 0-2 2V18.5a2 2 0 0 0 2 2h9a2 2 0 0 0 2-2V6.5a2 2 0 0 0-2-2h-1.5'),
      DovoIconPath.stroke('M9.5 3h4a1 1 0 0 1 1 1v1a1 1 0 0 1 -1 1h-4a1 1 0 0 1 -1 -1v-1a1 1 0 0 1 1 -1z'),
      DovoIconPath.stroke('M8.5 10h6M8.5 13.5h2.5'),
      DovoIconPath.erase('M13 17a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DovoIconPath.stroke('M13 17a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DovoIconPath.stroke('M17 15v2.2l1.4.9'),
    ]),
    0xE419: DovoIconDrawing('render', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6.75 5v2M6.75 19v-2M10.25 5v2M10.25 19v-2M13.75 5v2M13.75 19v-2M17.25 5v2M17.25 19v-2'),
      DovoIconPath.fill('M12 8.5Q12.4 11.6 15.5 12Q12.4 12.4 12 15.5Q11.6 12.4 8.5 12Q11.6 11.6 12 8.5z'),
    ]),
    0xE41A: DovoIconDrawing('frameRate', [
      DovoIconPath.stroke('M5.5 4h13a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M6.1 6.9h0.8a0.4 0.4 0 0 1 0.4 0.4v0.8a0.4 0.4 0 0 1 -0.4 0.4h-0.8a0.4 0.4 0 0 1 -0.4 -0.4v-0.8a0.4 0.4 0 0 1 0.4 -0.4zM9.77 6.9h0.8a0.4 0.4 0 0 1 0.4 0.4v0.8a0.4 0.4 0 0 1 -0.4 0.4h-0.8a0.4 0.4 0 0 1 -0.4 -0.4v-0.8a0.4 0.4 0 0 1 0.4 -0.4zM13.43 6.9h0.8a0.4 0.4 0 0 1 0.4 0.4v0.8a0.4 0.4 0 0 1 -0.4 0.4h-0.8a0.4 0.4 0 0 1 -0.4 -0.4v-0.8a0.4 0.4 0 0 1 0.4 -0.4zM17.1 6.9h0.8a0.4 0.4 0 0 1 0.4 0.4v0.8a0.4 0.4 0 0 1 -0.4 0.4h-0.8a0.4 0.4 0 0 1 -0.4 -0.4v-0.8a0.4 0.4 0 0 1 0.4 -0.4z'),
      DovoIconPath.stroke('M6.6 16.6a5.4 5.4 0 0 1 10.8 0'),
      DovoIconPath.stroke('M12 16.6L13.67 14.61'),
      DovoIconPath.fill('M10.7 16.6a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
    ]),
    0xE41B: DovoIconDrawing('save', [
      DovoIconPath.stroke('M5.5 3.5h10.3a2 2 0 0 1 1.4.6l2.7 2.7a2 2 0 0 1 .6 1.4v10.3a2 2 0 0 1-2 2h-13a2 2 0 0 1-2-2v-13a2 2 0 0 1 2-2z'),
      DovoIconPath.stroke('M8 3.5v3.5a1 1 0 0 0 1 1h5a1 1 0 0 0 1-1V3.5'),
      DovoIconPath.stroke('M7.5 20.5v-5a1 1 0 0 1 1-1h7a1 1 0 0 1 1 1v5'),
    ]),
    0xE41C: DovoIconDrawing('recovery', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M8 14.4a4 4 0 1 0 1.17-2.83L8 12.74'),
      DovoIconPath.stroke('M8 10.3v2.45h2.45'),
    ]),
    0xE41D: DovoIconDrawing('update', [
      DovoIconPath.stroke('M8.5 2.5h7a2.5 2.5 0 0 1 2.5 2.5v14a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 6 19v-14a2.5 2.5 0 0 1 2.5-2.5z'),
      DovoIconPath.stroke('M11 18.5h2'),
      DovoIconPath.stroke('M12 6.5v7M9.5 11 12 13.5l2.5-2.5'),
    ]),
    0xE41E: DovoIconDrawing('storageWarning', [
      DovoIconPath.stroke('M10.5 3H17a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V8.5z'),
      DovoIconPath.stroke('M12 9.5v4.6'),
      DovoIconPath.fill('M10.85 17.3a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
    ]),
    0xE41F: DovoIconDrawing('linkOff', [
      DovoIconPath.stroke('M12.23 16.86L10.39 18.7A3.6 3.6 0 0 1 5.3 13.61L7.14 11.77M11.77 7.14L13.61 5.3A3.6 3.6 0 0 1 18.7 10.39L16.86 12.23'),
      DovoIconPath.stroke('M8.5 3.5V6M3.5 8.5H6M15.5 20.5V18M20.5 15.5H18'),
    ]),
    0xE420: DovoIconDrawing('windowMinimize', [
      DovoIconPath.stroke('M7 17.5h10'),
    ]),
    0xE421: DovoIconDrawing('windowMaximize', [
      DovoIconPath.stroke('M7 4.5h10a2.5 2.5 0 0 1 2.5 2.5v10a2.5 2.5 0 0 1 -2.5 2.5h-10a2.5 2.5 0 0 1 -2.5 -2.5v-10a2.5 2.5 0 0 1 2.5 -2.5z'),
    ]),
    0xE422: DovoIconDrawing('pin', [
      DovoIconPath.stroke('M9 3.5h6l-1 1.5v4.5l3.5 3.5v1.5H6.5V13L10 9.5V5z'),
      DovoIconPath.stroke('M12 14.5v6'),
    ]),
    0xE423: DovoIconDrawing('pinFilled', [
      DovoIconPath.fill('M9 3.5h6l-1 1.5v4.5l3.5 3.5v1.5H6.5V13L10 9.5V5z'),
      DovoIconPath.stroke('M9 3.5h6l-1 1.5v4.5l3.5 3.5v1.5H6.5V13L10 9.5V5z'),
      DovoIconPath.stroke('M12 14.5v6'),
    ]),
    0xE424: DovoIconDrawing('overlay', [
      DovoIconPath.stroke('M5 4.5h10a2.5 2.5 0 0 1 2.5 2.5v6.5a2.5 2.5 0 0 1 -2.5 2.5h-10a2.5 2.5 0 0 1 -2.5 -2.5v-6.5a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.erase('M14 11.5h6a2 2 0 0 1 2 2v4.5a2 2 0 0 1 -2 2h-6a2 2 0 0 1 -2 -2v-4.5a2 2 0 0 1 2 -2z'),
      DovoIconPath.fill('M14 12h6a1.5 1.5 0 0 1 1.5 1.5v4.5a1.5 1.5 0 0 1 -1.5 1.5h-6a1.5 1.5 0 0 1 -1.5 -1.5v-4.5a1.5 1.5 0 0 1 1.5 -1.5z'),
      DovoIconPath.stroke('M14 12h6a1.5 1.5 0 0 1 1.5 1.5v4.5a1.5 1.5 0 0 1 -1.5 1.5h-6a1.5 1.5 0 0 1 -1.5 -1.5v-4.5a1.5 1.5 0 0 1 1.5 -1.5z'),
    ]),
    0xE425: DovoIconDrawing('captionPosition', [
      DovoIconPath.stroke('M6.5 3.5h11a3 3 0 0 1 3 3v11a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M9.1 15.6h5.8a1.1 1.1 0 0 1 1.1 1.1v0a1.1 1.1 0 0 1 -1.1 1.1h-5.8a1.1 1.1 0 0 1 -1.1 -1.1v0a1.1 1.1 0 0 1 1.1 -1.1z'),
      DovoIconPath.stroke('M12 6.9v6.2M10.5 8.4 12 6.9l1.5 1.5M10.5 11.6 12 13.1l1.5-1.5'),
    ]),
    0xE426: DovoIconDrawing('aspectRatio', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6.5 11.5v-3h3M17.5 12.5v3h-3'),
    ]),
    0xE427: DovoIconDrawing('safeArea', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6 10V8.5h1.5M16.5 8.5H18V10M18 14v1.5h-1.5M7.5 15.5H6V14M10.8 8.5h2.4M10.8 15.5h2.4'),
    ]),
    0xE428: DovoIconDrawing('mask', [
      DovoIconPath.stroke('M6.5 3.5h11a3 3 0 0 1 3 3v11a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M7.2 12a4.8 4.8 0 1 0 9.6 0a4.8 4.8 0 1 0 -9.6 0z'),
    ]),
    0xE429: DovoIconDrawing('blur', [
      DovoIconPath.fill('M4.4 5.5a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0zM10.45 5.5a1.55 1.55 0 1 0 3.1 0a1.55 1.55 0 1 0 -3.1 0zM17.4 5.5a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0zM3.95 12a1.55 1.55 0 1 0 3.1 0a1.55 1.55 0 1 0 -3.1 0zM9.8 12a2.2 2.2 0 1 0 4.4 0a2.2 2.2 0 1 0 -4.4 0zM16.95 12a1.55 1.55 0 1 0 3.1 0a1.55 1.55 0 1 0 -3.1 0zM4.4 18.5a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0zM10.45 18.5a1.55 1.55 0 1 0 3.1 0a1.55 1.55 0 1 0 -3.1 0zM17.4 18.5a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE42A: DovoIconDrawing('vignette', [
      DovoIconPath.stroke('M5.5 4.5h13a3 3 0 0 1 3 3v9a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-9a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6 12a6 3.8 0 1 0 12 0a6 3.8 0 1 0 -12 0z'),
    ]),
    0xE42B: DovoIconDrawing('chromaKey', [
      DovoIconPath.stroke('M6.5 3.5h11a3 3 0 0 1 3 3v11a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M3.5 8.5L8.5 3.5M3.5 14.5L14.5 3.5M4.38 19.62L19.62 4.38M9.5 20.5L20.5 9.5M15.5 20.5L20.5 15.5'),
      DovoIconPath.erase('M9.3 10.2a2.7 2.7 0 1 0 5.4 0a2.7 2.7 0 1 0 -5.4 0z'),
      DovoIconPath.erase('M6.8 20.5a5.2 5.2 0 0 1 10.4 0z'),
      DovoIconPath.fill('M9.3 10.2a2.7 2.7 0 1 0 5.4 0a2.7 2.7 0 1 0 -5.4 0z'),
      DovoIconPath.fill('M6.8 20.5a5.2 5.2 0 0 1 10.4 0z'),
      DovoIconPath.stroke('M6.8 20.5a5.2 5.2 0 0 1 10.4 0z'),
    ]),
    0xE42C: DovoIconDrawing('compare', [
      DovoIconPath.stroke('M6.5 3.5h11a3 3 0 0 1 3 3v11a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M12 3.5H6.5a3 3 0 0 0 -3 3v11a3 3 0 0 0 3 3H12z'),
      DovoIconPath.stroke('M12 2.5v19'),
    ]),
    0xE42D: DovoIconDrawing('palette', [
      DovoIconPath.stroke('M12 3.5c-4.7 0-8.5 3.8-8.5 8.5s3.8 8.5 8.5 8.5c.9 0 1.6-.7 1.6-1.5 0-.5-.2-.8-.4-1.1-.3-.3-.4-.6-.4-1 0-.9.7-1.6 1.6-1.6h1.9c2.6 0 4.7-2.1 4.7-4.7 0-4-3.8-7.1-8.5-7.1z'),
      DovoIconPath.fill('M6.6 12.2a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0zM8.7 8a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0zM13.5 8.2a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
    ]),
    0xE42E: DovoIconDrawing('fillColour', [
      DovoIconPath.stroke('M10 6.5l6 6-6 6-6-6z'),
      DovoIconPath.fill('M4 12.5h12l-6 6z'),
      DovoIconPath.stroke('M10 6.5 7.5 4'),
      DovoIconPath.fill('M19 13.6c-.9 1.1-1.9 2.4-1.9 3.4a1.9 1.9 0 0 0 3.8 0c0-1-1-2.3-1.9-3.4z'),
      DovoIconPath.stroke('M19 13.6c-.9 1.1-1.9 2.4-1.9 3.4a1.9 1.9 0 0 0 3.8 0c0-1-1-2.3-1.9-3.4z'),
    ]),
    0xE42F: DovoIconDrawing('textColour', [
      DovoIconPath.stroke('M7 15L12 4L17 15M8.68 11.3H15.32'),
      DovoIconPath.fill('M6.2 18h11.6a1.2 1.2 0 0 1 1.2 1.2v0.6a1.2 1.2 0 0 1 -1.2 1.2h-11.6a1.2 1.2 0 0 1 -1.2 -1.2v-0.6a1.2 1.2 0 0 1 1.2 -1.2z'),
    ]),
    0xE430: DovoIconDrawing('font', [
      DovoIconPath.stroke('M3.5 18.5L7.8 5L12.1 18.5M4.93 14H10.67'),
      DovoIconPath.stroke('M14.4 15.6a2.9 2.9 0 1 0 5.8 0a2.9 2.9 0 1 0 -5.8 0zM20.2 12.3v6.2'),
    ]),
    0xE431: DovoIconDrawing('bold', [
      DovoIconPath.stroke('M7 4.5h5.5a3.75 3.75 0 0 1 0 7.5H7zM7 12h6.5a3.75 3.75 0 0 1 0 7.5H7z'),
      DovoIconPath.stroke('M7.8 5.2h4.7a3.2 3.2 0 0 1 0 6.4H7.8zM7.8 12.4h5.7a3.2 3.2 0 0 1 0 6.4H7.8z'),
    ]),
    0xE432: DovoIconDrawing('italic', [
      DovoIconPath.stroke('M11 4.5h6M7 19.5h6M14 4.5l-4 15'),
    ]),
    0xE433: DovoIconDrawing('formatClear', [
      DovoIconPath.stroke('M4 7.5V5.5h12v2M10 5.5v13M8 18.5h4'),
      DovoIconPath.stroke('M15 14.5l5 5M20 14.5l-5 5'),
    ]),
    0xE434: DovoIconDrawing('alignLeft', [
      DovoIconPath.stroke('M4 5.25H20M4 9.75H14M4 14.25H20M4 18.75H14'),
    ]),
    0xE435: DovoIconDrawing('alignCenter', [
      DovoIconPath.stroke('M4 5.25H20M7 9.75H17M4 14.25H20M7 18.75H17'),
    ]),
    0xE436: DovoIconDrawing('alignRight', [
      DovoIconPath.stroke('M4 5.25H20M10 9.75H20M4 14.25H20M10 18.75H20'),
    ]),
    0xE437: DovoIconDrawing('alignTop', [
      DovoIconPath.stroke('M4 4.5h16'),
      DovoIconPath.stroke('M12 20V8.5M9 11.5l3-3 3 3'),
    ]),
    0xE439: DovoIconDrawing('alignBottom', [
      DovoIconPath.stroke('M4 19.5h16'),
      DovoIconPath.stroke('M12 4v11.5M9 12.5l3 3 3-3'),
    ]),
    0xE43A: DovoIconDrawing('bringForward', [
      DovoIconPath.stroke('M6 3.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.erase('M12 9.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.fill('M12 9.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M12 9.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
    ]),
    0xE43B: DovoIconDrawing('sendBackward', [
      DovoIconPath.fill('M6 3.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M6 3.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.erase('M12 9.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.erase('M12.5 12.5h2v2h-2z'),
      DovoIconPath.stroke('M12 9.5h6a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-6a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
    ]),
    0xE43C: DovoIconDrawing('transition', [
      DovoIconPath.stroke('M5 6.5h7a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-7a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M12 6.5h7a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5h-7a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.fill('M12 6.5a2.5 2.5 0 0 1 2.5 2.5v6a2.5 2.5 0 0 1 -2.5 2.5a2.5 2.5 0 0 1 -2.5 -2.5v-6a2.5 2.5 0 0 1 2.5 -2.5z'),
    ]),
    0xE43D: DovoIconDrawing('transitionFade', [
      DovoIconPath.stroke('M6.5 3.5h11a3 3 0 0 1 3 3v11a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M9 3.5H6.5a3 3 0 0 0 -3 3v11a3 3 0 0 0 3 3H9z'),
      DovoIconPath.fill('M11 7a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0zM11 12a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0zM11 17a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0zM13.8 9.5a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0zM13.8 14.5a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0z'),
    ]),
    0xE43E: DovoIconDrawing('transitionDissolve', [
      DovoIconPath.stroke('M3.5 12a5.2 5.2 0 1 0 10.4 0a5.2 5.2 0 1 0 -10.4 0zM10.1 12a5.2 5.2 0 1 0 10.4 0a5.2 5.2 0 1 0 -10.4 0z'),
      DovoIconPath.fill('M12 7.98A5.2 5.2 0 0 1 12 16.02A5.2 5.2 0 0 1 12 7.98z'),
    ]),
    0xE43F: DovoIconDrawing('transitionDipBlack', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M6 8.5C8.8 8.5 9.2 15.5 12 15.5S15.2 8.5 18 8.5z'),
      DovoIconPath.stroke('M6 8.5C8.8 8.5 9.2 15.5 12 15.5S15.2 8.5 18 8.5z'),
    ]),
    0xE440: DovoIconDrawing('transitionDipWhite', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M6 8.5C8.8 8.5 9.2 15.5 12 15.5S15.2 8.5 18 8.5'),
    ]),
    0xE441: DovoIconDrawing('transitionWipe', [
      DovoIconPath.stroke('M5.5 5h13a3 3 0 0 1 3 3v8a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-8a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M9 5v14'),
      DovoIconPath.stroke('M12.3 12h5.2M15.2 9.7l2.3 2.3-2.3 2.3'),
    ]),
    0xE442: DovoIconDrawing('transitionSlide', [
      DovoIconPath.stroke('M4.5 4h4a2 2 0 0 1 2 2v5a2 2 0 0 1 -2 2h-4a2 2 0 0 1 -2 -2v-5a2 2 0 0 1 2 -2zM15.5 4h4a2 2 0 0 1 2 2v5a2 2 0 0 1 -2 2h-4a2 2 0 0 1 -2 -2v-5a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M5 18.5h14M17 16.5l2 2-2 2'),
    ]),
    0xE443: DovoIconDrawing('arrowUp', [
      DovoIconPath.stroke('M12 19.5V4.5M6 10.5l6-6 6 6'),
    ]),
    0xE444: DovoIconDrawing('arrowDown', [
      DovoIconPath.stroke('M12 4.5v15M6 13.5l6 6 6-6'),
    ]),
    0xE445: DovoIconDrawing('arrowLeft', [
      DovoIconPath.stroke('M19.5 12H4.5M10.5 6l-6 6 6 6'),
    ]),
    0xE446: DovoIconDrawing('arrowRight', [
      DovoIconPath.stroke('M4.5 12h15M13.5 6l6 6-6 6'),
    ]),
    0xE447: DovoIconDrawing('captionAdd', [
      DovoIconPath.stroke('M6 3.5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3h-6.5L7.5 21v-3.5H6a3 3 0 0 1-3-3v-8a3 3 0 0 1 3-3z'),
      DovoIconPath.stroke('M12 7v7M8.5 10.5h7'),
    ]),
    0xE448: DovoIconDrawing('captionStyle', [
      DovoIconPath.stroke('M5.5 9.5h10a2.5 2.5 0 0 1 2.5 2.5v5a2.5 2.5 0 0 1-2.5 2.5h-10A2.5 2.5 0 0 1 3 17v-5a2.5 2.5 0 0 1 2.5-2.5z'),
      DovoIconPath.stroke('M6.5 9.5V7A2.5 2.5 0 0 1 9 4.5h9.5A2.5 2.5 0 0 1 21 7v5a2.5 2.5 0 0 1-2.5 2.5H18'),
      DovoIconPath.stroke('M6.5 16h5'),
    ]),
    0xE449: DovoIconDrawing('transcript', [
      DovoIconPath.stroke('M6 3.5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3h-6.5L7.5 21v-3.5H6a3 3 0 0 1-3-3v-8a3 3 0 0 1 3-3z'),
      DovoIconPath.stroke('M7 7.5h10M7 10.5h10M7 13.5h6'),
    ]),
    0xE44A: DovoIconDrawing('burnIn', [
      DovoIconPath.stroke('M12 21.3c3.6 0 6.3-2.6 6.3-6.1 0-3.1-1.9-5.4-3.7-7.4-.3 1.6-1 2.8-2.2 3.4.2-3-1.3-5.7-3.8-7.4.3 2.8-.9 4.6-2.3 6.3-1.4 1.7-2.6 3.5-2.6 5.1 0 3.5 2.7 6.1 6.3 6.1z'),
      DovoIconPath.stroke('M12 18.6a2.2 2.2 0 0 0 2.2-2.2c0-1.2-.9-2.2-2.2-3.5-1.3 1.3-2.2 2.3-2.2 3.5a2.2 2.2 0 0 0 2.2 2.2z'),
    ]),
    0xE44B: DovoIconDrawing('karaoke', [
      DovoIconPath.stroke('M8.5 17V5l3.2 1.4'),
      DovoIconPath.fill('M4.3 17.1a2.1 2.1 0 1 0 4.2 0a2.1 2.1 0 1 0 -4.2 0z'),
      DovoIconPath.stroke('M14.5 7h6M14.5 12h6M14.5 17h4'),
    ]),
    0xE44C: DovoIconDrawing('translate', [
      DovoIconPath.stroke('M3 6h9M7.5 3.5V6M5 6c.8 2.8 2.8 5 5.5 6.5M10 6c-.8 2.8-2.8 5-6 6.5'),
      DovoIconPath.stroke('M12.5 20.5 16.5 10l4 10.5M14 17h5'),
    ]),
    0xE44D: DovoIconDrawing('timing', [
      DovoIconPath.stroke('M4.5 13.5a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0 -15 0z'),
      DovoIconPath.stroke('M10 2.5h4M12 2.5V6'),
      DovoIconPath.fill('M12 13.5V9A4.5 4.5 0 0 1 16.5 13.5z'),
    ]),
    0xE44E: DovoIconDrawing('listen', [
      DovoIconPath.stroke('M6 10a6.5 6.5 0 1 1 12.2 3.2c-.6 1-1.3 1.6-2 2.3-.8.8-1.3 1.8-1.7 2.8a4 4 0 0 1-6.8 1.5'),
      DovoIconPath.stroke('M9.6 10a2.9 2.9 0 1 1 4.9 2.1'),
    ]),
    0xE44F: DovoIconDrawing('mic', [
      DovoIconPath.stroke('M9 6a3 3 0 0 1 6 0v4.5a3 3 0 0 1-6 0z'),
      DovoIconPath.stroke('M5.5 10.5a6.5 6.5 0 0 0 13 0M12 17v3.5M8.5 20.5h7'),
    ]),
    0xE450: DovoIconDrawing('micOff', [
      DovoIconPath.stroke('M9 6a3 3 0 0 1 6 0v4.5a3 3 0 0 1-6 0z'),
      DovoIconPath.stroke('M5.5 10.5a6.5 6.5 0 0 0 13 0M12 17v3.5M8.5 20.5h7'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE451: DovoIconDrawing('speakers', [
      DovoIconPath.stroke('M5 8a3.5 3.5 0 1 0 7 0a3.5 3.5 0 1 0 -7 0z'),
      DovoIconPath.stroke('M3 20.5a5.5 5.5 0 0 1 11 0'),
      DovoIconPath.stroke('M15.18 5.59A3.6 3.6 0 0 1 15.18 10.41M17.85 3.18A7.2 7.2 0 0 1 17.85 12.82'),
    ]),
    0xE452: DovoIconDrawing('noSpeech', [
      DovoIconPath.stroke('M5 8a3.5 3.5 0 1 0 7 0a3.5 3.5 0 1 0 -7 0z'),
      DovoIconPath.stroke('M3 20.5a5.5 5.5 0 0 1 11 0'),
      DovoIconPath.stroke('M15.18 5.59A3.6 3.6 0 0 1 15.18 10.41M17.85 3.18A7.2 7.2 0 0 1 17.85 12.82'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE453: DovoIconDrawing('askAi', [
      DovoIconPath.stroke('M6 3.5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3h-6.5L7.5 21v-3.5H6a3 3 0 0 1-3-3v-8a3 3 0 0 1 3-3z'),
      DovoIconPath.fill('M12 6.2Q12 10.5 16.3 10.5Q12 10.5 12 14.8Q12 10.5 7.7 10.5Q12 10.5 12 6.2z'),
    ]),
    0xE454: DovoIconDrawing('review', [
      DovoIconPath.stroke('M4 6l1.8 1.8L9.2 4.5M4.6 10.3l3.4 3.4M8 10.3l-3.4 3.4'),
      DovoIconPath.stroke('M12.5 6.2H20M12.5 12H20M12.5 17.8H20'),
    ]),
    0xE455: DovoIconDrawing('emoji', [
      DovoIconPath.stroke('M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0z'),
      DovoIconPath.fill('M7.85 10a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0zM13.85 10a1.15 1.15 0 1 0 2.3 0a1.15 1.15 0 1 0 -2.3 0z'),
      DovoIconPath.stroke('M8.3 14.2a4.5 4.5 0 0 0 7.4 0'),
    ]),
    0xE456: DovoIconDrawing('backspace', [
      DovoIconPath.stroke('M9.5 5H19a2.5 2.5 0 0 1 2.5 2.5v9A2.5 2.5 0 0 1 19 19H9.5L3 12z'),
      DovoIconPath.stroke('M11.8 9.5l5 5M16.8 9.5l-5 5'),
    ]),
    0xE457: DovoIconDrawing('beauty', [
      DovoIconPath.stroke('M3 13.5a7 7 0 1 0 14 0a7 7 0 1 0 -14 0z'),
      DovoIconPath.stroke('M7.2 15.2a3.8 3.8 0 0 0 5.6 0'),
      DovoIconPath.fill('M18.2 2.4Q18.2 5.6 21.4 5.6Q18.2 5.6 18.2 8.8Q18.2 5.6 15 5.6Q18.2 5.6 18.2 2.4z'),
    ]),
    0xE458: DovoIconDrawing('animation', [
      DovoIconPath.fill('M12.5 12a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DovoIconPath.stroke('M12.5 12a4 4 0 1 0 8 0a4 4 0 1 0 -8 0z'),
      DovoIconPath.stroke('M9.6 6.4a6.5 6.5 0 0 0 0 11.2'),
      DovoIconPath.stroke('M5.4 4.6a9.5 9.5 0 0 0 0 14.8'),
    ]),
    0xE459: DovoIconDrawing('note', [
      DovoIconPath.stroke('M6 3.5h12a2.5 2.5 0 0 1 2.5 2.5v8.5l-6 6H6A2.5 2.5 0 0 1 3.5 18V6A2.5 2.5 0 0 1 6 3.5z'),
      DovoIconPath.fill('M14.5 20.5v-4a2 2 0 0 1 2-2h4z'),
      DovoIconPath.stroke('M14.5 20.5v-4a2 2 0 0 1 2-2h4'),
      DovoIconPath.stroke('M7.5 8.5h9M7.5 12h5'),
    ]),
    0xE45A: DovoIconDrawing('notify', [
      DovoIconPath.stroke('M7 10a5 5 0 0 1 10 0v3.3l1.5 2.7h-13L7 13.3z'),
      DovoIconPath.stroke('M10 18.8a2 2 0 0 0 4 0'),
      DovoIconPath.stroke('M4.29 6.7A8.2 8.2 0 0 1 6.73 3.22M17.27 3.22A8.2 8.2 0 0 1 19.71 6.7'),
    ]),
    0xE45B: DovoIconDrawing('hidden', [
      DovoIconPath.stroke('M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z'),
      DovoIconPath.stroke('M9 12a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z'),
      DovoIconPath.erase('M3.5 3.5l17 17'),
      DovoIconPath.stroke('M3.5 3.5l17 17'),
    ]),
    0xE45C: DovoIconDrawing('searchOff', [
      DovoIconPath.stroke('M4 10.5a6.5 6.5 0 1 0 13 0a6.5 6.5 0 1 0 -13 0z'),
      DovoIconPath.stroke('M15.3 15.3 20 20'),
      DovoIconPath.erase('M20.5 3.5 3.5 20.5'),
      DovoIconPath.stroke('M20.5 3.5 3.5 20.5'),
    ]),
    0xE45D: DovoIconDrawing('haptics', [
      DovoIconPath.stroke('M10.5 3.5h3A2.5 2.5 0 0 1 16 6v12a2.5 2.5 0 0 1-2.5 2.5h-3A2.5 2.5 0 0 1 8 18V6a2.5 2.5 0 0 1 2.5-2.5z'),
      DovoIconPath.stroke('M11 17.5h2'),
      DovoIconPath.stroke('M4.6 8.5v7M19.4 8.5v7'),
    ]),
    0xE45E: DovoIconDrawing('cloud', [
      DovoIconPath.stroke('M7 18.5a4.5 4.5 0 0 1-.4-9A6 6 0 0 1 18 10.8a3.9 3.9 0 0 1-.5 7.7z'),
    ]),
    0xE45F: DovoIconDrawing('bolt', [
      DovoIconPath.fill('M13.5 3 6 13.2h5.5l-1 7.8L18 10.8h-5.5z'),
      DovoIconPath.stroke('M13.5 3 6 13.2h5.5l-1 7.8L18 10.8h-5.5z'),
    ]),
    0xE460: DovoIconDrawing('none', [
      DovoIconPath.stroke('M3.5 12a8.5 8.5 0 1 0 17 0a8.5 8.5 0 1 0 -17 0z'),
      DovoIconPath.stroke('M6 6l12 12'),
    ]),
    0xE461: DovoIconDrawing('dot', [
      DovoIconPath.fill('M7 12a5 5 0 1 0 10 0a5 5 0 1 0 -10 0z'),
    ]),
    0xE462: DovoIconDrawing('rename', [
      DovoIconPath.stroke('M5 7.5h14a2.5 2.5 0 0 1 2.5 2.5v4a2.5 2.5 0 0 1-2.5 2.5H5A2.5 2.5 0 0 1 2.5 14v-4A2.5 2.5 0 0 1 5 7.5z'),
      DovoIconPath.stroke('M6 12h5'),
      DovoIconPath.erase('M17 6v12'),
      DovoIconPath.stroke('M17 4.5v15M15 4.5h4M15 19.5h4'),
    ]),
    0xE463: DovoIconDrawing('flag', [
      DovoIconPath.stroke('M5.5 21V4'),
      DovoIconPath.stroke('M5.5 4.5h11.2a.8.8 0 0 1 .6 1.3L15 9l2.3 3.2a.8.8 0 0 1-.6 1.3H5.5'),
    ]),
    0xE464: DovoIconDrawing('ripple', [
      DovoIconPath.stroke('M5 13.5h3a1.5 1.5 0 0 1 1.5 1.5v2.5A1.5 1.5 0 0 1 8 19H5a1.5 1.5 0 0 1-1.5-1.5V15A1.5 1.5 0 0 1 5 13.5zM13.5 13.5H19a1.5 1.5 0 0 1 1.5 1.5v2.5A1.5 1.5 0 0 1 19 19h-5.5a1.5 1.5 0 0 1-1.5-1.5V15a1.5 1.5 0 0 1 1.5-1.5z'),
      DovoIconPath.stroke('M19 7.5H9M12 4.5l-3 3 3 3'),
    ]),
    0xE465: DovoIconDrawing('liveText', [
      DovoIconPath.stroke('M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M4 15.5V18a2 2 0 0 0 2 2h2.5M15.5 20H18a2 2 0 0 0 2-2v-2.5'),
      DovoIconPath.stroke('M7.5 8.8h9M7.5 12h9M7.5 15.2h5.5'),
    ]),
    0xE500: DovoIconDrawing('convert', [
      DovoIconPath.stroke('M5 2.5h6.5A2.5 2.5 0 0 1 14 5v6.5A2.5 2.5 0 0 1 11.5 14H5a2.5 2.5 0 0 1 -2.5 -2.5V5A2.5 2.5 0 0 1 5 2.5z'),
      DovoIconPath.stroke('M2.5 11.4l1.9 -1.9a1.2 1.2 0 0 1 1.7 0l4.5 4.5'),
      DovoIconPath.fill('M8.8 6.4a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0z'),
      DovoIconPath.stroke('M17 10h1.5a3 3 0 0 1 3 3v5.5a3 3 0 0 1 -3 3H13a3 3 0 0 1 -3 -3V17'),
      DovoIconPath.stroke('M14 14l4 4M18 14.6V18h-3.4'),
    ]),
    0xE501: DovoIconDrawing('resize', [
      DovoIconPath.stroke('M5.5 13.5h4a2 2 0 0 1 2 2v4a2 2 0 0 1 -2 2h-4a2 2 0 0 1 -2 -2v-4a2 2 0 0 1 2 -2z'),
      DovoIconPath.stroke('M3.5 9.5v-3a3 3 0 0 1 3 -3h3M14.5 20.5h3a3 3 0 0 0 3 -3v-3'),
      DovoIconPath.stroke('M14 10l6 -6M15 3.5h5.5V9'),
    ]),
    0xE502: DovoIconDrawing('border', [
      DovoIconPath.stroke('M6.5 3.5h11a3 3 0 0 1 3 3v11a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3z'),
      DovoIconPath.fill('M9 8h6a1 1 0 0 1 1 1v6a1 1 0 0 1 -1 1h-6a1 1 0 0 1 -1 -1v-6a1 1 0 0 1 1 -1z'),
    ]),
    0xE503: DovoIconDrawing('deviceFrame', [
      DovoIconPath.stroke('M5.5 4h13a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z'),
      DovoIconPath.stroke('M2.5 8.5h19'),
      DovoIconPath.fill('M5.2 6.25a.85 .85 0 1 0 1.7 0a.85 .85 0 1 0 -1.7 0zM7.9 6.25a.85 .85 0 1 0 1.7 0a.85 .85 0 1 0 -1.7 0z'),
      DovoIconPath.stroke('M6.5 17l3.3 -3.3a1.3 1.3 0 0 1 1.8 0l3.4 3.4M14.2 15.3l.8 -.8a1.3 1.3 0 0 1 1.8 0l1.6 1.6'),
    ]),
    0xE504: DovoIconDrawing('collage', [
      DovoIconPath.stroke('M6.5 4h11a2.5 2.5 0 0 1 2.5 2.5v11a2.5 2.5 0 0 1 -2.5 2.5h-11a2.5 2.5 0 0 1 -2.5 -2.5v-11a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M12 4v16'),
      DovoIconPath.stroke('M4.4 15.4l2.4 -2.4a1.2 1.2 0 0 1 1.7 0l3.5 3.5M12 14.6l2.2 -2.2a1.2 1.2 0 0 1 1.7 0l3.7 3.7'),
      DovoIconPath.fill('M7.2 8.4a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0z'),
    ]),
    0xE505: DovoIconDrawing('contactSheet', [
      DovoIconPath.stroke('M6 3h12a2.5 2.5 0 0 1 2.5 2.5v13a2.5 2.5 0 0 1 -2.5 2.5h-12a2.5 2.5 0 0 1 -2.5 -2.5v-13a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.fill('M7.3 6.5h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM11.05 6.5h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM14.8 6.5h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM7.3 10.55h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM11.05 10.55h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM14.8 10.55h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM7.3 14.6h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM11.05 14.6h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6zM14.8 14.6h1.9a.6 .6 0 0 1 .6 .6v1.9a.6 .6 0 0 1 -.6 .6h-1.9a.6 .6 0 0 1 -.6 -.6v-1.9a.6 .6 0 0 1 .6 -.6z'),
    ]),
    0xE506: DovoIconDrawing('splitTiles', [
      DovoIconPath.stroke('M5.5 3.5h3.2a2 2 0 0 1 2 2v3.2a2 2 0 0 1 -2 2h-3.2a2 2 0 0 1 -2 -2v-3.2a2 2 0 0 1 2 -2zM15.3 3.5h3.2a2 2 0 0 1 2 2v3.2a2 2 0 0 1 -2 2h-3.2a2 2 0 0 1 -2 -2v-3.2a2 2 0 0 1 2 -2zM5.5 13.3h3.2a2 2 0 0 1 2 2v3.2a2 2 0 0 1 -2 2h-3.2a2 2 0 0 1 -2 -2v-3.2a2 2 0 0 1 2 -2zM15.3 13.3h3.2a2 2 0 0 1 2 2v3.2a2 2 0 0 1 -2 2h-3.2a2 2 0 0 1 -2 -2v-3.2a2 2 0 0 1 2 -2z'),
      DovoIconPath.fill('M15.6 7.1a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
      DovoIconPath.stroke('M4.2 19.3l2.3-2.3a1 1 0 0 1 1.4 0l2.5 2.5M14 19.3l2.3-2.3a1 1 0 0 1 1.4 0l2.5 2.5'),
    ]),
    0xE507: DovoIconDrawing('removeBackground', [
      DovoIconPath.stroke('M3.5 8V6a2.5 2.5 0 0 1 2.5 -2.5h2M16 3.5h2a2.5 2.5 0 0 1 2.5 2.5v2M3.5 16v2a2.5 2.5 0 0 0 2.5 2.5h2M16 20.5h2a2.5 2.5 0 0 0 2.5 -2.5v-2'),
      DovoIconPath.fill('M9.4 9.3a2.6 2.6 0 1 0 5.2 0a2.6 2.6 0 1 0 -5.2 0z'),
      DovoIconPath.fill('M7.2 18a4.8 4.8 0 0 1 9.6 0z'),
    ]),
    0xE508: DovoIconDrawing('photoColours', [
      DovoIconPath.stroke('M6.5 4h11a2.5 2.5 0 0 1 2.5 2.5v11a2.5 2.5 0 0 1 -2.5 2.5h-11a2.5 2.5 0 0 1 -2.5 -2.5v-11a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M4.4 13.4l3.4 -3.4a1.4 1.4 0 0 1 2 0l3.4 3.4'),
      DovoIconPath.fill('M13.8 8.6a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
      DovoIconPath.fill('M4 16h16v1.5a2.5 2.5 0 0 1 -2.5 2.5h-11a2.5 2.5 0 0 1 -2.5 -2.5z'),
      DovoIconPath.erase('M9.3 16v4M14.7 16v4', width: 1.4),
    ]),
    0xE509: DovoIconDrawing('gif', [
      DovoIconPath.stroke('M20.5 12.5v5a3 3 0 0 1 -3 3h-11a3 3 0 0 1 -3 -3v-11a3 3 0 0 1 3 -3h6'),
      DovoIconPath.stroke('M18 2.5v6M15 5.5h6'),
      DovoIconPath.stroke('M9.92 10.88H8.34a1.66 1.66 0 0 0 -1.66 1.66v1.73A1.66 1.66 0 0 0 8.34 15.92h1.58v-2.3H8.77M12.2 10.88v5.04M14.4 15.92v-5.04h2.59M14.4 13.4h2.16', width: 1.4),
    ]),
    0xE50A: DovoIconDrawing('gifFrames', [
      DovoIconPath.stroke('M5 2.5h6.5A2.5 2.5 0 0 1 14 5v6.5A2.5 2.5 0 0 1 11.5 14H5a2.5 2.5 0 0 1 -2.5 -2.5V5A2.5 2.5 0 0 1 5 2.5z'),
      DovoIconPath.stroke('M6.9 6.33H5.69a1.27 1.27 0 0 0 -1.27 1.27v1.32A1.27 1.27 0 0 0 5.69 10.18h1.21v-1.76H6.02M8.5 6.33v3.85M10.1 10.18v-3.85h1.98M10.1 8.25h1.65', width: 1.2),
      DovoIconPath.stroke('M17 10h1.5a3 3 0 0 1 3 3v5.5a3 3 0 0 1 -3 3H13a3 3 0 0 1 -3 -3V17'),
      DovoIconPath.stroke('M10 18.4l1.9 -1.9a1.1 1.1 0 0 1 1.6 0l5 5'),
      DovoIconPath.fill('M17.1 14a1.1 1.1 0 1 0 2.2 0a1.1 1.1 0 1 0 -2.2 0z'),
    ]),
    0xE50B: DovoIconDrawing('wallpaper', [
      DovoIconPath.stroke('M8.5 2.5h7a2.5 2.5 0 0 1 2.5 2.5v14a2.5 2.5 0 0 1 -2.5 2.5h-7a2.5 2.5 0 0 1 -2.5 -2.5v-14a2.5 2.5 0 0 1 2.5 -2.5z'),
      DovoIconPath.stroke('M10.5 6.5h3'),
      DovoIconPath.fill('M6.9 15.6l2.3 -2.3a1.2 1.2 0 0 1 1.7 0l2.3 2.3 1.3 -1.3a1.2 1.2 0 0 1 1.7 0l.9 .9v3.8a1.6 1.6 0 0 1 -1.6 1.6h-7a1.6 1.6 0 0 1 -1.6 -1.6z'),
    ]),
    0xE50C: DovoIconDrawing('pdfToPhotos', [
      DovoIconPath.stroke('M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M14 3l5 5'),
      DovoIconPath.fill('M14 3v4a1 1 0 0 0 1 1h4z'),
      DovoIconPath.stroke('M5.5 17.8l3.1 -3.1a1.3 1.3 0 0 1 1.8 0l4 4M13.1 16.4l.6 -.6a1.3 1.3 0 0 1 1.8 0l3 3'),
      DovoIconPath.fill('M8.6 10.6a1.4 1.4 0 1 0 2.8 0a1.4 1.4 0 1 0 -2.8 0z'),
    ]),
    0xE50D: DovoIconDrawing('photoTools', [
      DovoIconPath.stroke('M20 13.5V17a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3h6'),
      DovoIconPath.stroke('M4 16.5l3.8-3.8a1.5 1.5 0 0 1 2.1 0l6.2 6.2M14 15.8l.9-.9a1.5 1.5 0 0 1 2.1 0l3 3'),
      DovoIconPath.fill('M18.5 1.8Q18.5 5.5 22.2 5.5Q18.5 5.5 18.5 9.2Q18.5 5.5 14.8 5.5Q18.5 5.5 18.5 1.8z'),
    ]),
    0xE50E: DovoIconDrawing('photosToPdf', [
      DovoIconPath.stroke('M14 3.5H7.5a2 2 0 0 0 -2 2V19a2 2 0 0 0 2 2h9a2 2 0 0 0 2 -2V8M14 3.5l4.5 4.5'),
      DovoIconPath.fill('M14 3.5v3.5a1 1 0 0 0 1 1h3.5z'),
      DovoIconPath.stroke('M8.5 17.5l2.2 -2.2a1.1 1.1 0 0 1 1.5 0l3.3 3.3'),
      DovoIconPath.fill('M8.9 11.8a1.3 1.3 0 1 0 2.6 0a1.3 1.3 0 1 0 -2.6 0z'),
    ]),
  };
}
