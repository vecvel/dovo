/// The pages the More tab opens, grouped as it lists them; [path] is the route under `/more`
/// (Profile, Tools › …, About › …). Settings, Licences and the editor's settings have their own
/// routes.
enum MoreDestination {
  profile('profile'),
  speedTest('tools/speed-test'),
  streamCheck('tools/stream-check'),
  mediaInfo('tools/media-info'),
  dataUsage('tools/data-usage'),
  storage('tools/storage'),
  speakerCare('tools/speaker-care'),
  about('about'),
  privacy('about/privacy'),
  terms('about/terms');

  const MoreDestination(this.path);

  final String path;
}
