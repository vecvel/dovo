// EXTENDED: S2-W (slice S2 share of INT-106: the Files & Media Home text, BUILD_PLAN v1.2 §1A)
// EXTENDED: S3-W (slice S3 share of INT-106: documents, Open with Dovo and the iOS Share
// Extension; ARCH v1.2 §5.2, §5.6, §9.3)
// EXTENDED: S4-W (slice S4 share of INT-106: the PDF tools and saved signatures; HOM plan §8.5,
// ARCH v1.2 §5.2, §9.1)
// EXTENDED: S5-W (slice S5 share of AIS-36/INT-106: imported fonts and caption presets of the rich
// subtitles, in builds with DOVO_AUTO_CAPTIONS; AI_STUDIO_PLAN D-61, D-62; on-device only)

/// The Privacy Policy and Terms of Use as structured data, rendered by the legal screen.
///
/// Edited in order UX-42 (v1.1) → ST-05 (speed-test providers, V2-406) → S2-W (Files & Media Home)
/// → S3-W (documents, share-in) → S4-W (PDF tools, saved signatures) → S5-W (imported fonts, caption
/// presets) → AIS-36 → INT-106 (ARCH §9.5).
library;

import '../../flags.dart';

/// Where the app shows the third-party licences (the Auto captions terms point here, ARCH §20.3).
const String openSourceLicencesLocation = 'Settings › About › Open-source licences';

/// The footer of About, the Privacy Policy and the Terms of Use; the store listings' copyright is
/// "2026 Dovo" (owner 2026-12-05).
const String dovoCopyright = '© 2026 Dovo';

/// Bumped to the release date of the version that ships the video editor (INT-05).
const String legalEffectiveDate = '11 October 2026';

/// A paragraph, or a bulleted list when [bullets] is set.
class LegalBlock {
  const LegalBlock.paragraph(String this.text) : bullets = null;

  const LegalBlock.bullets(List<LegalBullet> this.bullets) : text = null;

  final String? text;
  final List<LegalBullet>? bullets;
}

/// One list item; [lead] is set in bold before the text.
class LegalBullet {
  const LegalBullet(this.text, {this.lead});

  final String text;
  final String? lead;
}

class LegalSection {
  const LegalSection(this.heading, this.blocks);

  final String heading;
  final List<LegalBlock> blocks;
}

class LegalDocumentText {
  const LegalDocumentText({
    required this.title,
    required this.summary,
    required this.sections,
    required this.contactPrompt,
  });

  final String title;

  /// The short version, shown first.
  final String summary;
  final List<LegalSection> sections;

  /// Lead-in for the contact line, shown only when a support email is set.
  final String contactPrompt;
}

// ---- Files & Media Home (S2-W; ARCH v1.2 §5.2–§5.4, §9.4, §9.5) ----
//
// INT-106 folds the blocks below into the final 1.2.0 text.

/// What the Files & Media Home stores ("What Dovo stores on your device").
const List<LegalBullet> filesHomeStoredBullets = [
  LegalBullet(
    lead: 'Dovo folders',
    'Photos, videos, documents and other files you import into Dovo folders, from your photo library, '
    'your files or other apps. Every import is a copy: the original is never changed, moved or deleted. '
    "Dovo folders live in Dovo's own storage on this device and are not shown in other apps.",
  ),
  LegalBullet(
    lead: 'Library database',
    'A small database on your device that lists your Dovo folders and files: names, sizes, dates, '
    'favourites, the last 50 files you opened, how you sort each folder, and photo details read from the '
    'files themselves, such as the date taken, camera and size in pixels.',
  ),
  LegalBullet(
    lead: 'Recently deleted',
    'Files and folders you delete from Dovo folders are kept in Recently deleted for 30 days so you can '
    'restore them, and are then removed for good. Until then they still use storage on your device.',
  ),
  LegalBullet(
    lead: 'Thumbnails',
    'Small previews of your photos, videos and files, kept in the app\'s cache so the Home scrolls smoothly. '
    'They are not included in backups and are made again when needed.',
  ),
];

/// What backups include (its own paragraph after the stored-data list).
const String filesHomeBackupText =
    'Backups: on iPhone, iPad and Mac, Dovo folders, Recently deleted and the library database are '
    'included in your device and iCloud backups; an import that has not finished yet is not. On Android they '
    "are not in Google's cloud backup, which holds at most 25 MB per app (a larger app would lose its whole "
    'cloud backup, your player data included); they move to a new phone with a direct phone-to-phone '
    'transfer, or you can save them out first. '
    "On computers they are kept in the app's data folder and are part of any backup you make of it.";

/// Photo library access and getting files out ("Files and permissions").
const List<LegalBullet> filesHomePermissionBullets = [
  LegalBullet(
    lead: 'Photo library on the Home',
    'Only if you choose "Show my photo library" in the Photos tab, Dovo asks to see your photo library '
    'and shows its photos there. On iPhone and iPad you can allow only selected photos, and on Android 14 '
    'and later only selected photos and videos. Dovo only reads your photo library; it never changes or '
    'deletes anything in it. Importing with the photo picker needs no access: Dovo receives only the '
    'items you pick.',
  ),
  LegalBullet(
    lead: 'Pictures folders on computers',
    'On Mac, Windows and Linux, the Photos tab can also list the pictures in your Pictures folder and on '
    'connected drives once you choose to show them. Dovo only reads these files.',
  ),
  LegalBullet(
    lead: 'Saving and sharing files',
    'Save to Files, Save to Downloads, Save to Photos, Share and Open in another app always hand over a copy; '
    'a copy made for sharing is temporary and removed afterwards, and saving to your photo library adds the '
    'copy without reading the rest of the library.',
  ),
];

/// The Files & Media Home choices ("Your choices").
const List<LegalBullet> filesHomeChoiceBullets = [
  LegalBullet(
    'Restore files or remove them for good in Home › Folders › Recently deleted (Empty now), and see how much '
    'space Dovo folders and Recently deleted use in Settings › Library storage.',
  ),
  LegalBullet('Clear the list of files you opened recently with Clear under Recents on Home.'),
  LegalBullet("Allow or remove Dovo's access to your photo library at any time in your device's settings."),
  LegalBullet(
    'Dovo folders are stored inside the app: uninstalling Dovo, or on Android clearing its storage, '
    'deletes them and everything in them. Save the files you want to keep somewhere else first.',
  ),
];

/// The Terms of Use section of the Files & Media Home.
const LegalSection filesHomeTermsSection = LegalSection('Dovo folders', [
  LegalBlock.paragraph(
    "Files you import are copies kept in Dovo's own storage on your device. Removing a file from "
    'Recently deleted, with Empty now or after 30 days, is permanent, and uninstalling the app removes '
    'Dovo folders and everything in them. Keep your own backups of files you care about.',
  ),
]);

// ---- Documents and share-in (S3-W; ARCH v1.2 §3, §5.2, §5.6, §9.3) ----

/// Files other apps hand to Dovo ("What Dovo stores on your device").
const List<LegalBullet> documentsStoredBullets = [
  LegalBullet(
    lead: 'Files shared with Dovo',
    'When you open a photo or document with Dovo, or share photos, videos or documents to Dovo from '
    'another app, Dovo saves a copy in your Dovo library (at the top level, or in the folder you pick when '
    'sharing). The original in the other app is never changed.',
  ),
  LegalBullet(
    lead: 'Share extension (iPhone and iPad)',
    'When you share to Dovo, its share extension first puts the copy in a storage area on your device that '
    'only Dovo and its extension can use. Dovo moves it into your Dovo folders the next time it '
    'opens and then removes it from that area; a share that was interrupted is removed after 24 hours. So the '
    'extension can list your folders, Dovo also keeps the names of your Dovo folders there (no file '
    'names). This area is not included in backups.',
  ),
];

/// Viewing documents ("Files and permissions").
const List<LegalBullet> documentsPermissionBullets = [
  LegalBullet(
    lead: 'Documents',
    "PDFs, Office files, text and other documents open on your device: PDFs in Dovo's PDF viewer, text "
    'and spreadsheets in its own viewers, and on iPhone, iPad and Mac other files in the system preview as '
    "read-only previews. Viewing never changes the file. A file Dovo can't show goes to another app only "
    'when you choose Open in another app.',
  ),
  LegalBullet(
    lead: 'Documents in your folders',
    'The Documents tab also lists the documents in the folders you added to your library. Dovo only reads '
    'their names, sizes and dates to list them, and opens one only when you do; it never renames, moves or '
    'deletes them.',
  ),
  LegalBullet(
    lead: 'Opening files with Dovo',
    'Photos and documents another app opens with Dovo are copied into your Dovo library and shown. Videos, streams '
    'and links opened with Dovo play as before.',
  ),
];

/// The Terms of Use section on documents.
const LegalSection documentsTermsSection = LegalSection('Documents', [
  LegalBlock.paragraph(
    'Dovo shows documents for reading only, and viewing never changes them. A document can look different '
    'from the app that made it; to edit one, use Open in another app.',
  ),
]);

// ---- PDF tools and saved signatures (S4-W; HOM plan §8.5, ARCH v1.2 §5.2, §9.1) ----
//
// The tools run where the platform's PDF engine offers them (iPhone, iPad, Mac, Android); the text
// names no platform so it stays true as the Android annotate and sign tools arrive. INT-106 folds
// them into the final 1.2.0 text.

/// Saved signatures ("What Dovo stores on your device").
const List<LegalBullet> pdfToolsStoredBullets = [
  LegalBullet(
    lead: 'Saved signatures',
    'If you save a signature to sign PDFs (drawn, typed or made from a photo), Dovo keeps it as a picture '
    "only on this device, in the app's private storage. Saved signatures are not in your Dovo folders, are "
    'not shown in other apps, and are not included in backups or moved to a new device. You can keep up to '
    '10; delete one while signing, or all of them in Settings › Privacy. A photo you pick for a signature is '
    'used only to make that picture and is then deleted.',
  ),
];

/// The PDF tools ("Files and permissions").
const List<LegalBullet> pdfToolsPermissionBullets = [
  LegalBullet(
    lead: 'PDF tools',
    'Organise pages, Merge, Annotate, Sign and Compress run entirely on your device; nothing is uploaded. '
    'Each saves its result as a new file next to the original, or in your Dovo library for a file from another app or '
    'folder, and the original is never changed. Only if you choose Replace for a PDF in your Dovo folders '
    'is that file overwritten by the new version. Signing places a picture of your signature on the page; it '
    'is not a certificate-based digital signature. Importing a signature from a photo uses the system photo '
    'picker (the file picker on Mac), so Dovo receives only the photo you pick.',
  ),
];

/// The saved-signature choice ("Your choices").
const List<LegalBullet> pdfToolsChoiceBullets = [
  LegalBullet('Delete saved signatures one by one while signing, or all at once in Settings › Privacy.'),
];

/// The Terms of Use section on the PDF tools.
const LegalSection pdfToolsTermsSection = LegalSection('PDF tools and signatures', [
  LegalBlock.paragraph(
    'The PDF tools save new files and leave the original as it was, unless you choose Replace for a file in '
    'your Dovo folders. A signature you place with Dovo is a picture of your signature, not a '
    'certificate-based digital signature, and Dovo does not verify who signed. Sign only documents you '
    'are entitled to sign, and check the result before you share it.',
  ),
]);

// ---- Rich subtitles (S5-W; AI_STUDIO_PLAN D-61, D-62; ARCH v1.2 §5.2, §9.1) ----
//
// The bullets below join the policy and the terms only in builds with DOVO_AUTO_CAPTIONS, the
// flag slice S5 extends to the rich subtitles (BUILD_PLAN v1.2 §1A). S5 runs on the device only, so
// no host is named and none is added. INT-106 folds them into the final 1.2.0 text.

/// What the rich subtitles store ("What Dovo stores on your device").
const List<LegalBullet> richSubtitlesStoredBullets = [
  LegalBullet(
    lead: 'Imported fonts',
    'On iPhone, iPad and Android, font files you import for captions and titles are copied into '
    "Dovo's own storage on this device, so every project can use them. The file you picked is never "
    'changed. Imported fonts are kept with your video editing projects, so on Android they are not '
    'included in device backups either.',
  ),
  LegalBullet(
    lead: 'Caption presets',
    'On iPhone, iPad and Android, the caption styles you save as presets, kept in one file in '
    "Dovo's storage on this device and shared by all your projects.",
  ),
];

/// How the rich subtitles use files ("Files and permissions").
const List<LegalBullet> richSubtitlesPermissionBullets = [
  LegalBullet(
    lead: 'Fonts',
    'On iPhone, iPad and Android, when you import a font, Dovo receives only the file you pick in the '
    'system file picker.',
  ),
  LegalBullet(
    lead: 'Captions',
    'On iPhone, iPad and Android, caption styling, word timings and karaoke, timing and emoji tools, fonts, '
    'presets, and caption file import and export all work on your device. Nothing is uploaded.',
  ),
];

/// What the user can delete ("Your choices").
const List<LegalBullet> richSubtitlesChoiceBullets = [
  LegalBullet(
    'On iPhone, iPad and Android, delete imported fonts in Settings › Video editor › Fonts (captions that '
    "use a deleted font show in the app’s default font), and caption presets in the editor's Caption presets sheet.",
  ),
];

// Same builds as Share on Wi-Fi (DOVO_WIFI_SHARE, slice S11).

/// How Share on Wi-Fi uses the network ("Files and permissions").
// Same builds as Speaker care (DOVO_SPEAKER_CARE).
const List<LegalBullet> speakerCarePermissionBullets = [
  LegalBullet(
    lead: 'Microphone in Speaker care',
    'On iPhone and iPad, used only while you run the microphone test or Auto check. The test recording stays '
    'on your device and is deleted when you leave the test; Auto check keeps only its score.',
  ),
];

const List<LegalBullet> wifiSharePermissionBullets = [
  LegalBullet(
    lead: 'Share on Wi-Fi',
    'On iPhone and iPad, when you share a video on Wi-Fi, Dovo serves that one file from your device to '
    'people on the same local network, and announces the share there so nearby Dovo devices can find it. '
    'Nothing leaves your local network and nothing goes to us. The share stops when you stop it or close it.',
  ),
  LegalBullet(
    lead: 'Who watches',
    'A nearby Dovo device joins only after you allow it. A browser joins with the link or QR code you show, '
    'and the name its viewer types. You see everyone watching and can remove anyone.',
  ),
  LegalBullet(
    lead: 'Watch together',
    'Your play, pause, seek and speed go to the people watching together, so their playback stays in step '
    'with yours. If you let viewers control playback, their play, pause and seek reach your player too.',
  ),
];

/// What the user can stop ("Your choices").
const List<LegalBullet> wifiShareChoiceBullets = [
  LegalBullet(
    'On iPhone and iPad, stop a share in the player\'s Options › Share on Wi-Fi › Stop sharing; remove a '
    'viewer there at any time. iOS asks once for local network access; you can turn it off in the Settings app.',
  ),
];

/// The terms for imported fonts, after "Editing and exports".
const LegalSection richSubtitlesTermsSection = LegalSection('Fonts and caption styles', [
  LegalBlock.paragraph(
    'On iPhone, iPad and Android, only import fonts you have the right to use in the videos you make and '
    "share. Some font licences don't allow this. Dovo points out a font whose licence restricts "
    "embedding, but it doesn't check your licence. The fonts Dovo offers for titles and captions, "
    'including the Noto fonts for other writing systems, are open-source fonts listed with their '
    'licences in $openSourceLicencesLocation.',
  ),
]);

const LegalDocumentText privacyPolicyText = LegalDocumentText(
  title: 'Privacy Policy',
  summary: 'Dovo keeps everything on your device. There are no accounts, no analytics, no ads and no '
      'tracking, and nothing you watch, edit or type is sent to us. The only extra downloads are fonts for '
      'titles and captions when you first use them, and the optional speech model for Auto captions, only '
      'after you agree.',
  contactPrompt: 'Questions about this policy?',
  sections: [
    LegalSection('Who we are', [
      LegalBlock.paragraph(
        'Dovo ("the app") is made by vecvel. This policy explains what the app stores, '
        'where it stores it, and when it connects to the internet.',
      ),
    ]),
    LegalSection('What Dovo stores on your device', [
      LegalBlock.paragraph('To work the way you expect, Dovo saves a few things in its own storage on your device:'),
      LegalBlock.bullets([
        LegalBullet('Watch history and resume points, so you can continue where you left off.'),
        LegalBullet(
          'Video Playlists and the library folders you add. Folders are saved as references to where they are; your '
          'files are never copied, moved or changed.',
        ),
        LegalBullet(
          'Per-video settings, such as subtitle and audio delay and picture adjustments, and app preferences '
          'like volume, playback speed and double-tap seek.',
        ),
        LegalBullet(
          'Your profile, if you choose to fill it in: name, email address, phone number and date of birth. '
          'Every field is optional.',
        ),
        LegalBullet(
          'On iPhone, iPad and Android, video editing projects: your edits and the files the editor makes for '
          'them, such as voice recordings, freeze frames, reversed clips, optimized copies for smoother editing, '
          'thumbnails and audio waveforms. Projects refer to your original videos, photos and music where they '
          'are. Editing never changes, moves, renames or deletes your originals. On Android, video editing '
          'projects are not included in device backups.',
        ),
        LegalBullet(
          'On iPhone, iPad and Android, videos and photos you add to a project from your photo library, and files '
          "you drop into the editor, are copied into Dovo's own storage so the project keeps working. Deleting a "
          'project removes copies no other project uses.',
        ),
        LegalBullet(
          'On iPhone, iPad and Android, if you use Auto captions: the speech model you downloaded, and the text '
          'transcribed from your videos so captions can be adjusted later without transcribing again. They are '
          'never uploaded.',
        ),
        ...filesHomeStoredBullets,
        ...documentsStoredBullets,
        ...pdfToolsStoredBullets,
        if (FeatureFlags.richSubtitles) ...richSubtitlesStoredBullets,
      ]),
      LegalBlock.paragraph(filesHomeBackupText),
      LegalBlock.paragraph(
        'This information stays on your device. It is not uploaded, synced or shared, and we cannot see it.',
      ),
    ]),
    LegalSection("What Dovo doesn't do", [
      LegalBlock.bullets([
        LegalBullet('No accounts or sign-in.'),
        LegalBullet('No analytics, telemetry or crash reporting.'),
        LegalBullet('No advertising and no advertising identifiers.'),
        LegalBullet(
          'No tracking across apps or websites, and no selling or sharing of personal data. The one exception '
          'is a speed test you agree to run on the open measurement network, described below.',
        ),
      ]),
    ]),
    LegalSection('When Dovo uses the internet', [
      LegalBlock.paragraph('Dovo connects to the internet only when you ask it to:'),
      LegalBlock.bullets([
        LegalBullet(
          lead: 'Videos and streams',
          'When you open a link, Dovo fetches the video directly from that address. Like any website, the '
          'server that hosts it sees the usual details of the connection, such as your IP address, and handles '
          'them under its own policies.',
        ),
        LegalBullet(
          lead: 'Speed test',
          "By default, the test exchanges test data directly with Cloudflare's public speed test servers "
          '(speed.cloudflare.com) to measure latency, download and upload speed. It sends no personal data, '
          'profile details or viewing history. Cloudflare sees the usual details of the connection, such as '
          'your IP address, and handles them under its own policies.',
        ),
        LegalBullet(
          lead: 'Speed test on the open measurement network',
          'Only if the usual test servers are busy or unreachable, and only if you agree when asked, the test '
          'runs on Measurement Lab (M-Lab), an open network that measures internet performance for research. '
          'Dovo asks locate.measurementlab.net for a nearby test server and then exchanges test data with '
          'that server (an address on measurement-lab.org). It sends no personal data, profile details or '
          'viewing history. M-Lab publishes the results of every test publicly, including your IP address. '
          'Your answer is remembered, and you can change it at any time in Settings › Privacy. If you say no, '
          'the test never uses M-Lab.',
        ),
        LegalBullet(
          lead: 'Stream check',
          'Contacts the address you enter, plus any address it redirects to and, for a playlist, its first '
          'quality level, to see whether the link responds and what it serves. Only a small part of a file '
          'is downloaded.',
        ),
        LegalBullet(
          lead: 'Speech model for Auto captions',
          'On iPhone, iPad and Android, only if you choose to create captions automatically, and only after you '
          'agree, Dovo downloads a speech recognition model (about 31 to 181 MB, depending on the quality you '
          'pick) from Hugging Face (huggingface.co), which delivers it through its download network on hf.co. '
          'The request contains only the model\'s file name. No video, audio, captions or personal data are '
          'sent. Hugging Face sees the usual details of the connection, such as your IP address, and handles them '
          'under its own policies. After the download, captions are created entirely on your device, even when '
          'you are offline.',
        ),
        LegalBullet(
          lead: 'Fonts for titles and captions',
          'On iPhone, iPad and Android, Dovo includes one font and downloads the others the first time you need '
          'them: when you open the font list, choose a font, open a project that uses one, or type a signature. '
          'Each font (about 20 KB to 2 MB) comes from GitHub (raw.githubusercontent.com), where the font makers '
          "publish them. The request contains only the font's file name. No text, video or personal data are "
          'sent. GitHub sees the usual details of the connection, such as your IP address, and handles them '
          'under its own policies. Downloaded fonts stay on your device and work offline.',
        ),
      ]),
      LegalBlock.paragraph(
        'Files on your device that you play, edit, inspect, export or browse are processed on your device and '
        'are never uploaded.',
      ),
    ]),
    LegalSection('Files and permissions', [
      LegalBlock.paragraph(
        'Dovo reads only the files and folders you choose to open, add to your library or add to a project, and '
        "on phones and tablets the videos you place in its own folder. It doesn't scan the rest of your storage, "
        'and it never changes, moves or deletes your videos, photos or music.',
      ),
      LegalBlock.bullets([
        LegalBullet(
          lead: 'Photo library',
          'On iPhone, iPad and Android, when you add photos or videos to a project, Dovo receives only the items you pick. When you save an '
          "export to Photos or your gallery, Dovo adds that video and doesn't read the rest of your library.",
        ),
        LegalBullet(
          lead: 'Microphone',
          'On iPhone, iPad and Android, used only while you record a voiceover in the editor. Recordings stay in that project on your device.',
        ),
        LegalBullet(
          lead: 'Notifications (Android)',
          'Used only to show export and caption progress while Dovo is in the background, if you allow it.',
        ),
        ...filesHomePermissionBullets,
        ...documentsPermissionBullets,
        ...pdfToolsPermissionBullets,
        if (FeatureFlags.richSubtitles) ...richSubtitlesPermissionBullets,
        if (FeatureFlags.wifiShare) ...wifiSharePermissionBullets,
        if (FeatureFlags.speakerCare) ...speakerCarePermissionBullets,
      ]),
    ]),
    LegalSection('Your choices', [
      LegalBlock.bullets([
        LegalBullet('Edit or clear your profile at any time in Settings › Profile.'),
        LegalBullet('Allow or stop speed tests on the open measurement network at any time in Settings › Privacy.'),
        LegalBullet(
          'Clear your watch history and resume points from Continue watching on Home, or manage saved data in '
          'Settings › Storage & history.',
        ),
        LegalBullet(
          "On iPhone, iPad and Android, delete video editing projects in the editor's Projects screen. This "
          'removes the project and the files made for it, never your originals.',
        ),
        LegalBullet(
          'On iPhone, iPad and Android, delete the Auto captions speech model, and clear editor thumbnails, waveforms and optimized copies, in '
          'Settings › Storage & history or Settings › Video editor.',
        ),
        LegalBullet(
          'On phones and tablets, uninstalling Dovo removes everything it stored, and on Android so does '
          'clearing its storage in system settings.',
        ),
        LegalBullet(
          'On computers, uninstalling may leave its saved settings behind. Clear your profile in Settings › '
          'Profile and your history in Settings › Storage & history first.',
        ),
        ...filesHomeChoiceBullets,
        ...pdfToolsChoiceBullets,
        if (FeatureFlags.richSubtitles) ...richSubtitlesChoiceBullets,
        if (FeatureFlags.wifiShare) ...wifiShareChoiceBullets,
      ]),
    ]),
    LegalSection("Children's privacy", [
      LegalBlock.paragraph(
        "Dovo doesn't collect personal information from anyone, including children. Anything entered in the "
        'app stays on the device it was entered on.',
      ),
    ]),
    LegalSection('Changes to this policy', [
      LegalBlock.paragraph(
        'If this policy changes, the updated version will appear in the app with a new effective date.',
      ),
    ]),
  ],
);

const LegalDocumentText termsOfUseText = LegalDocumentText(
  title: 'Terms of Use',
  summary: 'Dovo is provided as is, for personal and evaluation use. You are responsible for what you open '
      'and play with it.',
  contactPrompt: 'Questions about these terms?',
  sections: [
    LegalSection('Agreement', [
      LegalBlock.paragraph(
        'These terms apply to your use of Dovo ("the app"), made by vecvel. By installing or '
        "using the app you agree to them. If you don't agree, please don't use the app.",
      ),
    ]),
    LegalSection('License', [
      LegalBlock.paragraph(
        'Dovo is proprietary software. $dovoCopyright. All rights reserved. You may view and test the app for '
        'personal and evaluation purposes only. You may not:',
      ),
      LegalBlock.bullets([
        LegalBullet(
          'Copy, modify, adapt, translate, distribute, sell, lease or sublicense the app or any part of it without '
          'prior written consent from vecvel.',
        ),
        LegalBullet('Reverse engineer, decompile or disassemble the app, except where applicable law allows it.'),
        LegalBullet('Remove, alter or obscure any proprietary notices, labels or marks.'),
      ]),
    ]),
    LegalSection('Your content', [
      LegalBlock.paragraph(
        'Dovo plays and edits the files and streams you choose. You are responsible for the content you open, '
        'edit and publish with it, and for having the rights to the footage, music, images and fonts you use. '
        "vecvel doesn't provide, host or endorse any content you play or create.",
      ),
      LegalBlock.paragraph(
        "Don't use Dovo to break the law, to infringe anyone's rights, or to disrupt the services you stream "
        'from or test against.',
      ),
    ]),
    LegalSection('Editing and exports', [
      LegalBlock.paragraph(
        'On iPhone, iPad and Android, the video editor never changes your original files; exports are new files. '
        'Keep your own backups of projects and exports you care about. Export presets named after YouTube, '
        'Instagram or TikTok are conveniences and are not made or endorsed by those services.',
      ),
    ]),
    if (FeatureFlags.richSubtitles) richSubtitlesTermsSection,
    filesHomeTermsSection,
    documentsTermsSection,
    pdfToolsTermsSection,
    LegalSection('Auto captions', [
      LegalBlock.paragraph(
        'On iPhone, iPad and Android, automatically created captions may contain mistakes. Review them before you '
        'publish or share a video.',
      ),
      LegalBlock.paragraph(
        'Dovo uses open-source software and fonts and, on iPhone, iPad and Android, open-source speech '
        'recognition models for Auto captions, each under its own licence. You can read these licences in '
        '$openSourceLicencesLocation.',
      ),
    ]),
    LegalSection('Trademarks', [
      LegalBlock.paragraph(
        '"Dovo", "vecvel" and associated logos are trademarks of vecvel. YouTube, Instagram and TikTok are '
        'trademarks of their respective owners.',
      ),
    ]),
    LegalSection('No warranty', [
      LegalBlock.paragraph(
        'The app is provided "as is", without warranty of any kind, express or implied, including the warranties '
        'of merchantability, fitness for a particular purpose and non-infringement. Results from the built-in '
        'tools, such as speed test measurements and data usage estimates, export size estimates and '
        'automatically created captions, are approximate.',
      ),
    ]),
    LegalSection('Limitation of liability', [
      LegalBlock.paragraph(
        'To the fullest extent the law allows, vecvel and the authors of the app are not liable for any claim, '
        'damages or other liability, whether in contract, tort or otherwise, arising from, out of or in '
        "connection with the app or its use. Some places don't allow certain limitations, so parts of this "
        'section may not apply to you.',
      ),
    ]),
    LegalSection('Privacy', [
      LegalBlock.paragraph('How the app handles information is described in the Privacy Policy.'),
    ]),
    LegalSection('Changes to these terms', [
      LegalBlock.paragraph(
        'These terms may change from time to time. The current version and its effective date are always '
        'available in Settings › About. If you keep using the app after a change, you accept the updated terms.',
      ),
    ]),
  ],
);
