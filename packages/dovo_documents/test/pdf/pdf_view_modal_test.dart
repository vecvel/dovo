import 'package:dovo_documents/pdf.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('PdfView disables UiKitView hit-testing while a modal route covers it', (tester) async {
    const info = PdfDocumentInfo(
      handle: 1,
      pageCount: 1,
      pageSizes: [PdfPageSize(612, 792)],
      locked: false,
      allowsPrinting: true,
      allowsCopying: true,
    );

    late BuildContext viewerContext;
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: WidgetsApp(
        color: const Color(0xFF000000),
        pageRouteBuilder: <T>(RouteSettings settings, WidgetBuilder builder) =>
            PageRouteBuilder<T>(settings: settings, pageBuilder: (c, _, __) => builder(c)),
        home: Builder(
          builder: (context) {
            viewerContext = context;
            return const PdfView(document: info, platform: TargetPlatform.iOS);
          },
        ),
      ),
    ));

    UiKitView uiKitView() => tester.widget<UiKitView>(find.byType(UiKitView));
    IgnorePointer ignoreOfView() => tester.widget<IgnorePointer>(find.ancestor(of: find.byType(UiKitView), matching: find.byType(IgnorePointer)).first);

    expect(ignoreOfView().ignoring, isFalse);
    expect(uiKitView().hitTestBehavior, PlatformViewHitTestBehavior.opaque);
    expect(uiKitView().gestureRecognizers, isNotEmpty);

    Navigator.of(viewerContext).push(PageRouteBuilder<void>(
      opaque: false,
      pageBuilder: (_, __, ___) => const SizedBox.expand(),
    ));
    await tester.pump();

    expect(ignoreOfView().ignoring, isTrue);
    expect(uiKitView().hitTestBehavior, PlatformViewHitTestBehavior.transparent);
    expect(uiKitView().gestureRecognizers, isEmpty);

    Navigator.of(viewerContext).pop();
    await tester.pump();

    expect(ignoreOfView().ignoring, isFalse);
    expect(uiKitView().hitTestBehavior, PlatformViewHitTestBehavior.opaque);
    expect(uiKitView().gestureRecognizers, isNotEmpty);
  });
}
