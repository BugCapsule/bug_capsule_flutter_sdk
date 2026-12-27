import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Masks [child] in Experience Analytics session recordings and keeps its
/// text out of tap events. The area is painted over with a flat box before
/// a frame is encoded; nothing inside it is ever recorded. Use it for
/// anything private the SDK cannot recognise by itself (text drawn with
/// `CustomPaint`, charts, avatars painted by `Ink`, account numbers in
/// images). Text, text fields, images, platform views (WebView, maps) and
/// video textures are masked without it.
///
/// There is no unmask: recordings mask all text by default (decision D3).
/// It changes nothing else: layout, painting, hit testing and semantics are
/// those of [child].
class BugCapsuleMask extends SingleChildRenderObjectWidget {
  const BugCapsuleMask({super.key, required Widget super.child});

  @override
  RenderBugCapsuleMask createRenderObject(BuildContext context) =>
      RenderBugCapsuleMask();
}

/// The render object of [BugCapsuleMask]: a plain proxy the recorder and
/// the tap inspector recognise.
class RenderBugCapsuleMask extends RenderProxyBox {
  RenderBugCapsuleMask([super.child]);
}
