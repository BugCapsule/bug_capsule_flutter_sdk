import 'dart:math';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../runtime/experience_link.dart';
import 'engine.dart';
import 'mask.dart';
import 'model.dart';
import 'scrub_worker.dart';

/// What a pointer went down on: the hit render objects, innermost first.
class EaHit {
  EaHit(this.position, this.viewId, this.path, {this.direction});
  final Offset position;
  final int viewId;
  final List<RenderObject> path;

  /// EA-58d: the recorded screen's direction when the pointer went down
  /// (before a tap callback can navigate).
  final String? direction;
}

/// Reads the widget and render trees for Experience Analytics: which
/// control a tap hit (a stable key, never its text unless allowed), which
/// scrollable a drag moved, and where the recorder must paint masks.
/// Every entry point is total: on any error it answers "unknown" (no
/// element, no frame), never throws into the app.
abstract final class EaInspector {
  static RenderView? renderViewFor(int viewId) {
    for (final v in RendererBinding.instance.renderViews) {
      if (v.flutterView.viewId == viewId) return v;
    }
    return RendererBinding.instance.renderViews.firstOrNull;
  }

  /// Logical size of the view.
  static Size? viewSize(int viewId) {
    final v = renderViewFor(viewId);
    return v == null || v.size.isEmpty ? null : v.size;
  }

  static EaHit? hitTest(Offset position, int viewId) {
    try {
      final result = HitTestResult();
      WidgetsBinding.instance.hitTestInView(result, position, viewId);
      return EaHit(position, viewId, [
        for (final e in result.path)
          if (e.target is RenderObject) e.target as RenderObject,
      ], direction: recordedDirection());
    } catch (_) {
      return null;
    }
  }

  /// The element chain (root → innermost) that owns the hit render objects.
  static List<Element> elementChain(EaHit hit) {
    // Every render ancestor of the innermost target: some render objects
    // forward hit tests without adding themselves to the path.
    final targets = Set<RenderObject>.identity()..addAll(hit.path);
    RenderObject? up = hit.path.isEmpty ? null : hit.path.first;
    for (var i = 0; up != null && i < 4000; i++) {
      targets.add(up);
      up = up.parent;
    }
    final chain = <Element>[];
    Element? current = WidgetsBinding.instance.rootElement;
    var guard = 0;
    while (current != null && guard++ < 4000) {
      chain.add(current);
      Element? next;
      current.visitChildElements((c) {
        RenderObject? ro;
        try {
          ro = c.renderObject;
        } catch (_) {}
        if (ro != null && targets.contains(ro)) next = c;
      });
      current = next;
    }
    return chain;
  }

  // ------------------------------------------------------------- targets

  /// Platform controls, outermost meaning first (role per type).
  static String? _namedRole(Widget w) => switch (w) {
    ButtonStyleButton() ||
    IconButton() ||
    FloatingActionButton() ||
    CupertinoButton() ||
    BackButton() ||
    CloseButton() ||
    MenuItemButton() ||
    RawChip() ||
    PopupMenuButton() ||
    DropdownButton() ||
    SegmentedButton() => 'button',
    Checkbox() || CheckboxListTile() => 'checkbox',
    Switch() || SwitchListTile() || CupertinoSwitch() => 'switch',
    Radio() || RadioListTile() => 'radio',
    Slider() || RangeSlider() || CupertinoSlider() => 'slider',
    TextField() || CupertinoTextField() => 'textbox',
    ListTile() || ExpansionTile() => 'listitem',
    Tab() || NavigationDestination() => 'tab',
    PopupMenuItem() || DropdownMenuItem() => 'menuitem',
    _ => null,
  };

  static bool _generic(Widget w) =>
      w is GestureDetector ||
      w is InkResponse ||
      w is EditableText ||
      (w is Semantics && w.properties.button == true);

  static bool _isText(Widget w) =>
      w is TextField || w is CupertinoTextField || w is EditableText;

  /// Resolves the tapped control. [elementText]: include a scrubbed visible
  /// label (never for text fields or inside [BugCapsuleMask]). The same as
  /// [capture] then [EaRawTarget.resolve] on this isolate.
  static EaTarget? resolve(
    EaHit hit, {
    required bool elementText,
    required String Function(String) scrub,
  }) {
    try {
      final raw = capture(hit, elementText: elementText);
      if (raw == null) return null;
      return raw.target(raw.resolve(scrub));
    } catch (_) {
      return null;
    }
  }

  /// D68 c: the tapped control as captured on the UI isolate: key
  /// candidates, type names and the collapsed visible text (≤ 1,024 units),
  /// unscrubbed and held only in memory; no regex runs here.
  static EaRawTarget? capture(EaHit hit, {required bool elementText}) {
    try {
      final size = viewSize(hit.viewId);
      if (size == null || size.isEmpty) return null;
      final chain = elementChain(hit);
      if (chain.length < 2) return null;
      var targetIndex = -1;
      for (var i = chain.length - 1; i >= 0; i--) {
        final w = chain[i].widget;
        if (_namedRole(w) != null || _generic(w)) {
          targetIndex = i;
          break;
        }
      }
      // A generic detector inside a named control (its own InkWell) belongs
      // to that control.
      if (targetIndex >= 0 && _namedRole(chain[targetIndex].widget) == null) {
        // Material buttons nest their detector ~20 elements deep.
        for (var i = targetIndex - 1; i >= 0 && i >= targetIndex - 40; i--) {
          if (_namedRole(chain[i].widget) != null) {
            targetIndex = i;
            break;
          }
        }
      }
      final interactive = targetIndex >= 0;
      if (!interactive) targetIndex = chain.length - 1;
      // EA-58g (r2-contract v0.16, D152): a tap in a lazy list or grid row
      // names the row, or the control inside it; an item-click detector
      // above the row (or none) gives the row itself.
      final rows = rowLevels(chain);
      if (rows.isNotEmpty && (!interactive || targetIndex < rows.last)) {
        targetIndex = _unwrapRow(chain, rows.last);
      }
      final target = chain[targetIndex];
      final w = target.widget;
      var masked = false;
      for (final e in chain) {
        if (e.widget is BugCapsuleMask) masked = true;
      }
      final role =
          _namedRole(w) ??
          (w is EditableText
              ? 'textbox'
              : (w is Semantics && w.properties.button == true)
              ? 'button'
              : null);
      String? label;
      if (elementText && !masked && role != 'textbox' && !_isText(w)) {
        label = _labelText(target);
      }
      Rect? box;
      final ro = target.renderObject;
      if (ro is RenderBox && ro.attached && ro.hasSize) {
        box = _globalRect(ro, hit.viewId);
      }
      final p = hit.position;
      final frame = docFrame(chain, hit, size);
      return EaRawTarget(
        keys: rows.isEmpty ? _keys(chain, targetIndex) : const [],
        type: EaCapture.cut(chain[targetIndex].widget.runtimeType.toString()),
        path: _path(chain, targetIndex, rows),
        repeated: rows.isNotEmpty,
        tagType: EaCapture.cut(w.runtimeType.toString()),
        role: role,
        label: label,
        box: box == null
            ? null
            : {
                'x': EaNormalize.unit(box.left / size.width),
                'y': EaNormalize.unit(box.top / size.height),
                'w': EaNormalize.unit(box.width / size.width),
                'h': EaNormalize.unit(box.height / size.height),
              },
        interactive: interactive,
        x: p.dx / size.width,
        y: p.dy / size.height,
        relX: box == null || box.width <= 0
            ? null
            : (p.dx - box.left) / box.width,
        relY: box == null || box.height <= 0
            ? null
            : (p.dy - box.top) / box.height,
        view: frame?.$1,
        docY: frame?.$2,
        direction: hit.direction ?? screenDirection(chain),
      );
    } catch (_) {
      return null;
    }
  }

  static String _dir(Directionality d) =>
      d.textDirection == TextDirection.rtl ? 'rtl' : 'ltr';

  /// EA-58c (r2-contract v0.15, D140): the **screen's** text direction for
  /// an event on the element at the end of [chain] (root → element): the
  /// `Directionality` that wraps the whole page of the route it is in (one
  /// on the page's single-child spine, before its first branch), else the
  /// one above the route. Never a `Directionality` around part of the page
  /// (a forced-LTR phone, IBAN or OTP field in an RTL page, or an RTL
  /// island in an LTR page). Read on every call, without depending on it
  /// (no rebuild is scheduled). Null outside any navigator.
  static String? screenDirection(List<Element> chain) {
    try {
      var nav = -1;
      for (var i = 0; i < chain.length; i++) {
        if (chain[i].widget is Navigator) nav = i;
      }
      if (nav < 0) return null;
      var overlay = -1;
      for (var i = nav + 1; i < chain.length; i++) {
        if (chain[i].widget is Overlay) {
          overlay = i;
          break;
        }
      }
      if (overlay < 0) return _above(chain[nav]);
      // chain[overlay + 1] holds one child per overlay entry; the route's
      // page starts at chain[overlay + 2].
      for (var i = overlay + 2; i < chain.length; i++) {
        final w = chain[i].widget;
        if (w is Directionality) return _dir(w);
        if (i + 1 < chain.length && _children(chain[i]) > 1) break;
      }
      return _above(chain[overlay]);
    } catch (_) {
      return null;
    }
  }

  /// [screenDirection] for an element that is not under a tap (a
  /// scrollable): its own ancestor chain.
  static String? screenDirectionOf(BuildContext context) {
    try {
      final e = context as Element;
      final up = <Element>[e];
      e.visitAncestorElements((a) {
        up.add(a);
        return up.length < 4000;
      });
      return screenDirection(up.reversed.toList());
    } catch (_) {
      return null;
    }
  }

  /// [screenDirection] of the top page of the app's first navigator: for
  /// events with no element (screen views, swipes, lifecycle). Null when
  /// there is no navigator.
  static String? topScreenDirection() {
    try {
      final root = WidgetsBinding.instance.rootElement;
      if (root == null) return null;
      // Breadth first to the first Navigator, then down its Overlay to the
      // last (top) entry.
      final queue = <Element>[root];
      Element? nav;
      for (var seen = 0; queue.isNotEmpty && seen < 4000; seen++) {
        final e = queue.removeAt(0);
        if (e.widget is Navigator) {
          nav = e;
          break;
        }
        e.visitChildElements(queue.add);
      }
      if (nav == null) return null;
      final chain = <Element>[];
      nav.visitAncestorElements((a) {
        chain.add(a);
        return chain.length < 4000;
      });
      final path = [...chain.reversed, nav];
      Element? e = nav;
      for (var i = 0; e != null && i < 200; i++) {
        Element? last;
        e.visitChildElements((c) => last = c);
        e = last;
        if (e != null) path.add(e);
        if (e != null && e.widget is Overlay) {
          // The theater, then its top entry, then the page's spine.
          for (var k = 0; k < 2 + 200 && e != null; k++) {
            Element? top;
            e.visitChildElements((c) => top = c);
            e = top;
            if (e != null) path.add(e);
            if (k >= 1 && e != null && _children(e) != 1) break;
          }
          break;
        }
      }
      return screenDirection(path);
    } catch (_) {
      return null;
    }
  }

  /// EA-58d (D143): whether [e] is out of view: under `Offstage`, a
  /// disabled `TickerMode` (an overlay entry under an opaque route), a
  /// hidden `Visibility`, or an `IndexedStack` child that is not the
  /// selected one. Read without depending on any of them.
  static bool hiddenElement(Element e) {
    var hidden = false;
    try {
      // The elements just below the current ancestor, nearest first.
      final below = <Element>[e];
      e.visitAncestorElements((a) {
        final w = a.widget;
        if ((w is Offstage && w.offstage) ||
            (w is TickerMode && !w.enabled) ||
            (w is Visibility && !w.visible)) {
          hidden = true;
        } else if (w is IndexedStack && below.length >= 4) {
          // IndexedStack → its stack → a visibility scope → ExcludeFocus →
          // the child; read from the widgets (also while it mounts).
          final focus = below[below.length - 3].widget;
          final child = below[below.length - 4].widget;
          final at = w.children.indexWhere((c) => identical(c, child));
          if (at >= 0
              ? at != (w.index ?? 0)
              : (focus is ExcludeFocus && focus.excluding)) {
            hidden = true;
          }
        }
        below.add(a);
        if (below.length > 6) below.removeAt(0);
        return !hidden;
      });
    } catch (_) {}
    return hidden;
  }

  /// EA-58d (D143): the screen being recorded: the top page route of the
  /// innermost visible observed navigator (`BugCapsuleNavigatorObserver`).
  /// A dialog or sheet is not a page, so the page under it is returned.
  /// Null when no observed navigator has a visible page.
  static (PageRoute<dynamic>, NavigatorState)? recordedPage() {
    try {
      (PageRoute<dynamic>, NavigatorState)? best;
      var bestDepth = -1;
      final all = List.of(ExperienceLink.navigators);
      for (final r in all) {
        final nav = r.navigator.target;
        if (nav == null || !nav.mounted) continue;
        final page = r.topPage;
        if (page == null) continue;
        final el = nav.context as Element;
        if (hiddenElement(el)) continue;
        final above = <Element>{};
        el.visitAncestorElements((a) {
          above.add(a);
          return above.length < 4000;
        });
        if (_covered(above, all)) continue;
        final depth = above.length;
        if (depth > bestDepth) {
          bestDepth = depth;
          best = (page, nav);
        }
      }
      return best;
    } catch (_) {
      return null;
    }
  }

  /// EA-58f: a navigator inside an observed navigator is out of view
  /// unless it is inside that navigator's top page (a page pushed on the
  /// root navigator covers the tabs under it, also while it animates in).
  static bool _covered(Set<Element> above, List<EaNavigatorRoutes> all) {
    for (final o in all) {
      final outer = o.navigator.target;
      if (outer == null || !outer.mounted) continue;
      if (!above.contains(outer.context)) continue;
      // The outer navigator's own top page (its registry can also hold
      // routes an observer saw in nested navigators).
      PageRoute<dynamic>? top;
      for (final w in o.routes.reversed) {
        final r = w.target;
        if (r is PageRoute && r.isActive && identical(r.navigator, outer)) {
          top = r;
          break;
        }
      }
      if (top == null) continue;
      final ctx = top.subtreeContext;
      if (ctx is! Element || !above.contains(ctx)) return true;
    }
    return false;
  }

  /// EA-58d: the text direction of [recordedPage]: a `Directionality` that
  /// wraps the whole page (on its single-child spine), else the one above
  /// the page; before the page is first built, the navigator's.
  static String? recordedDirection() {
    final found = recordedPage();
    if (found == null) return null;
    final (page, nav) = found;
    try {
      final ctx = page.subtreeContext;
      if (ctx is Element && ctx.mounted) {
        Element? e = ctx;
        for (var i = 0; e != null && i < 200; i++) {
          final w = e.widget;
          if (w is Directionality) return _dir(w);
          Element? only;
          var n = 0;
          e.visitChildElements((c) {
            only = c;
            n++;
          });
          e = n == 1 ? only : null;
        }
        return _above(ctx);
      }
      return _above(nav.context as Element);
    } catch (_) {
      return null;
    }
  }

  static String? _above(Element e) {
    final d = e.getInheritedWidgetOfExactType<Directionality>();
    return d == null ? null : _dir(d);
  }

  static int _children(Element e) {
    var n = 0;
    e.visitChildElements((_) => n++);
    return n;
  }

  /// EA-58 (r2-contract v0.13): the touch in the document of the nearest
  /// vertical scrollable around it, in logical pixels of the window:
  /// `view.{w, h}` is the window, `scrollY` how far the content has moved
  /// up from its top, and `docH` the content height plus the fixed chrome
  /// (window height − scrollable height), so `(scrollY + h) / docH` is 1 at
  /// the end of the content. The second value is the touch's document y as
  /// a fraction of docH. The innermost vertical scrollable that can scroll
  /// is used (else the innermost vertical one); horizontal ones (a
  /// `PageView`, a carousel) are skipped. Null when no vertical scrollable
  /// holds the touch (fixed chrome) or it has no dimensions yet. Numbers
  /// only, never text.
  /// The contract's bound for `scrollY` and `docH` (validate.ts).
  static const _maxDoc = 100000000;

  static (Map<String, Object?>, double)? docFrame(
    List<Element> chain,
    EaHit hit,
    Size size,
  ) {
    try {
      ScrollableState? first;
      ScrollableState? chosen;
      for (var i = chain.length - 1; i >= 0 && chosen == null; i--) {
        final e = chain[i];
        if (e is! StatefulElement) continue;
        final s = e.state;
        if (s is! ScrollableState) continue;
        if (axisDirectionToAxis(s.axisDirection) != Axis.vertical) continue;
        first ??= s;
        final p = s.position;
        if (p.hasContentDimensions && p.maxScrollExtent > p.minScrollExtent) {
          chosen = s;
        }
      }
      final s = chosen ?? first;
      if (s == null) return null;
      final p = s.position;
      if (!p.hasPixels ||
          !p.hasContentDimensions ||
          !p.hasViewportDimension ||
          p.viewportDimension <= 0) {
        return null;
      }
      final ro = s.context.findRenderObject();
      if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
      final rect = _globalRect(ro, hit.viewId);
      if (rect == null || rect.height <= 0) return null;
      final y = hit.position.dy;
      if (y < rect.top || y > rect.bottom) return null;
      // Window pixels per scroll pixel (1 unless the list is scaled).
      final k = rect.height / p.viewportDimension;
      final extent = max(0.0, p.maxScrollExtent - p.minScrollExtent);
      final content = (extent + p.viewportDimension) * k;
      // From the visual top: a reversed list starts at its bottom.
      final moved = s.axisDirection == AxisDirection.up
          ? p.maxScrollExtent - p.pixels
          : p.pixels - p.minScrollExtent;
      final scrollY = (moved * k).clamp(0.0, extent * k);
      final docH = content + max(0.0, size.height - rect.height);
      if (docH <= 0) return null;
      int px(double v) => max(1, min(20000, v.round()));
      return (
        <String, Object?>{
          'w': px(size.width),
          'h': px(size.height),
          'scrollY': min(_maxDoc, scrollY.round()),
          'docH': max(px(size.height), min(_maxDoc, docH.round())),
        },
        ((scrollY + y) / docH).clamp(0.0, 1.0),
      );
    } catch (_) {
      return null;
    }
  }

  /// Stable, text-free key candidates: a `ValueKey<String>` or a Semantics
  /// identifier on the control or its 3 nearest ancestors, in order (the
  /// first that normalizes to a key wins, [EaRawTarget.resolve]); else its
  /// type plus a letter hash of its structural path ([_path]).
  static List<(String, String, bool)> _keys(List<Element> chain, int index) {
    final out = <(String, String, bool)>[];
    for (var i = index; i >= 0 && i >= index - 3; i--) {
      final w = chain[i].widget;
      final k = w.key;
      if (k is ValueKey<String> && k.value.trim().isNotEmpty) {
        out.add(EaRawTarget.keyOf('key', k.value));
      }
      if (w is Semantics) {
        final id = w.properties.identifier;
        if (id != null && id.trim().isNotEmpty) {
          out.add(EaRawTarget.keyOf('id', id));
        }
      }
    }
    return out;
  }

  /// EA-58g: the [chain] indexes of lazy list and grid rows: children of a
  /// `SliverList`, `SliverGrid` or fixed / prototype / varied extent list
  /// built by a builder delegate (`ListView.builder` / `.separated`,
  /// `GridView.builder`, `SliverList.builder`, custom delegates), outermost
  /// first. Children given as a list (`ListView(children:)`,
  /// `SliverChildListDelegate`) are distinct elements, often a form, not
  /// rows ([_listChildIndex]); pages of a `PageView` are not rows.
  static List<int> rowLevels(List<Element> chain) {
    final out = <int>[];
    for (var i = 1; i < chain.length; i++) {
      final w = _lazyList(chain[i - 1]);
      if (w != null && w.delegate is! SliverChildListDelegate) out.add(i);
    }
    return out;
  }

  static SliverMultiBoxAdaptorWidget? _lazyList(Element parent) {
    if (parent is! SliverMultiBoxAdaptorElement) return null;
    final w = parent.widget;
    if (w is! SliverMultiBoxAdaptorWidget) return null;
    return w is SliverList ||
            w is SliverGrid ||
            w is SliverFixedExtentList ||
            w is SliverPrototypeExtentList ||
            w is SliverVariedExtentList
        ? w
        : null;
  }

  /// EA-58g: a child given as a list keeps its index in that list (not its
  /// position among the children built now, which shifts as it scrolls).
  static int? _listChildIndex(Element child, Element parent) {
    final w = _lazyList(parent);
    if (w == null || w.delegate is! SliverChildListDelegate) return null;
    final data = child.renderObject?.parentData;
    return data is SliverMultiBoxAdaptorParentData ? data.index : null;
  }

  /// The row's own widget under the wrappers a child delegate adds.
  static int _unwrapRow(List<Element> chain, int row) {
    var i = row;
    while (i + 1 < chain.length) {
      final w = chain[i].widget;
      final t = w.runtimeType.toString();
      if (w is KeyedSubtree ||
          w is AutomaticKeepAlive ||
          w is KeepAlive ||
          w is IndexedSemantics ||
          w is RepaintBoundary ||
          t == '_SelectionKeepAlive' ||
          t == 'NotificationListener<KeepAliveNotification>') {
        i++;
      } else {
        break;
      }
    }
    return i;
  }

  /// Types and sibling positions, ≤ 12 levels up from the control. EA-58g:
  /// inside a row, up to the row and 6 levels above the outermost row; each
  /// row step is `*` (`at` −2, no count), so the key is a template. Inside
  /// a child given as a list (≤ 60 levels up), up to 6 levels above it, its
  /// step being its index in the list.
  static List<(String, int, int)> _path(
    List<Element> chain,
    int index, [
    List<int> rows = const [],
  ]) {
    final out = <(String, int, int)>[];
    var top = rows.isEmpty ? index - 12 : min(index - 12, rows.first - 6);
    // A child given as a list: its index step is always in the path.
    for (var i = max(1, index - 60); i < top && i <= index; i++) {
      if (_listChildIndex(chain[i], chain[i - 1]) != null) {
        top = i - 6;
        break;
      }
    }
    for (var i = index; i >= 1 && i >= top; i--) {
      final e = chain[i];
      if (rows.contains(i)) {
        out.add((EaCapture.cut(e.widget.runtimeType.toString()), -2, 0));
        continue;
      }
      final listed = _listChildIndex(e, chain[i - 1]);
      if (listed != null) {
        out.add((EaCapture.cut(e.widget.runtimeType.toString()), listed, 2));
        continue;
      }
      final parent = chain[i - 1];
      var n = 0;
      var at = -1;
      parent.visitChildElements((c) {
        if (identical(c, e)) at = n;
        n++;
      });
      out.add((EaCapture.cut(e.widget.runtimeType.toString()), at, n));
    }
    return out;
  }

  /// Visible text under [target] (Text / RichText), collapsed, ≤ 1,024
  /// units. Null when there is none, or when a text field or mask is
  /// inside; the label is scrubbed and cut later ([EaRawTarget.resolve]).
  static String? _labelText(Element target) {
    final parts = <String>[];
    var blocked = false;
    var seen = 0;
    void visit(Element e) {
      if (blocked || seen++ > 300) return;
      final w = e.widget;
      if (w is EditableText || w is BugCapsuleMask) {
        blocked = true;
        return;
      }
      if (w is Text) {
        final s = w.data ?? w.textSpan?.toPlainText();
        if (s != null) parts.add(s);
        return;
      }
      if (w is RichText) {
        parts.add(w.text.toPlainText());
        return;
      }
      e.visitChildElements(visit);
    }

    visit(target);
    if (blocked) return null;
    final text = EaCapture.collapsedLabel(parts.join(' '));
    return text == null || text.isEmpty ? null : text;
  }

  /// Bounds of [box] in logical pixels of its view.
  static Rect? _globalRect(RenderBox box, int viewId) {
    final root = renderViewFor(viewId)?.child;
    if (root == null) return null;
    if (identical(box, root)) return Offset.zero & box.size;
    final m = box.getTransformTo(root);
    return MatrixUtils.transformRect(m, Offset.zero & box.size);
  }

  // ----------------------------------------------------------- scrolling

  /// The innermost scrollable under a drag along [vertical].
  static ScrollableState? scrollableFor(EaHit hit, {required bool vertical}) {
    try {
      final chain = elementChain(hit);
      for (var i = chain.length - 1; i >= 0; i--) {
        final e = chain[i];
        if (e is StatefulElement && e.state is ScrollableState) {
          final s = e.state as ScrollableState;
          final axis = axisDirectionToAxis(s.axisDirection);
          if ((axis == Axis.vertical) == vertical) return s;
        }
      }
    } catch (_) {}
    return null;
  }

  // ------------------------------------------------------------- masking

  /// Mask rectangles (logical pixels of [view]) for the current frame: text,
  /// text fields, images (also in box, shape and sliver decorations),
  /// platform views, video textures, error boxes and [BugCapsuleMask] areas.
  /// Subtrees that are not painted (offstage, never laid out, or skipped by
  /// their parent) paint nothing and are ignored. Null when the masks can't
  /// be determined (too many render objects, any error): the frame is then
  /// dropped (fail closed).
  static List<Rect>? maskRects(RenderView view, {int maxNodes = 20000}) {
    final root = view.child;
    if (root == null) return const [];
    final cache = _inkCache[root] ??= _InkCache();
    final last = cache.seen;
    // The painted render objects, in walk order, compared with the last
    // frame's on the fly: unchanged means no widget was mounted or moved
    // where it paints.
    var same = true;
    var seen = last;
    var at = 0;
    final out = <Rect>[];
    // Render objects that paint nothing this frame (and so neither do Ink
    // features under them: `InkFeature` skips what an ancestor does not
    // paint).
    final unpainted = Expando<bool>();
    var n = 0;
    var ok = true;
    void visit(RenderObject o) {
      if (!ok) return;
      if (++n > maxNodes) {
        ok = false;
        return;
      }
      if (same) {
        if (at < last.length && identical(last[at], o)) {
          at++;
        } else {
          same = false;
          seen = last.sublist(0, at)..add(o);
        }
      } else {
        seen.add(o);
      }
      if (o is RenderOffstage && o.offstage) {
        unpainted[o] = true;
        return;
      }
      // Never laid out: it has never painted (e.g. a route an initialRoute
      // or deep link built below the visible one).
      if ((o is RenderBox && !o.hasSize) ||
          (o is RenderSliver && o.geometry == null)) {
        unpainted[o] = true;
        return;
      }
      if (_masks(o)) {
        final r = _paintRect(o, root);
        if (r == null) {
          ok = false;
          return;
        }
        if (!r.isEmpty) out.add(r);
        return;
      }
      void child(RenderObject c) {
        bool painted;
        try {
          painted = o.paintsChild(c);
        } catch (_) {
          painted = true;
        }
        if (painted) {
          visit(c);
        } else {
          unpainted[c] = true;
        }
      }

      // An IndexedStack lays out every child but paints only the selected
      // one (the same one it gives to semantics).
      if (o is RenderIndexedStack) {
        RenderObject? shown;
        o.visitChildrenForSemantics((c) => shown = c);
        o.visitChildren((c) {
          if (identical(c, shown)) {
            visit(c);
          } else {
            unpainted[c] = true;
          }
        });
      } else {
        o.visitChildren(child);
      }
    }

    try {
      visit(root);
      if (same && at != last.length) {
        same = false;
        seen = last.sublist(0, at);
      }
      if (ok) {
        ok = _inkImages(root, out, n, cache, unpainted, unchanged: same);
      }
      cache.seen = ok ? seen : const [];
      if (!ok) cache.inks = null;
    } catch (_) {
      cache
        ..seen = const []
        ..inks = null;
      return null;
    }
    return ok ? out : null;
  }

  static final Expando<_InkCache> _inkCache = Expando('bugcapsule-ink');

  /// `Ink` paints its decoration on the enclosing Material's ink layer, not
  /// in its own render object: Ink widgets whose decoration has an image
  /// are masked over their box.
  ///
  /// Finding them takes an element walk (about 3 elements per render
  /// object). It is skipped when the painted render objects are exactly
  /// those of the previous frame: a newly mounted or moved `Ink` always
  /// brings its own render box, so no `Ink` can have appeared; the known
  /// ones are re-read (their decoration may have changed). The element
  /// budget follows the render objects seen ([renderNodes]), so it never
  /// drops a frame the render walk accepted.
  static bool _inkImages(
    RenderObject root,
    List<Rect> out,
    int renderNodes,
    _InkCache cache,
    Expando<bool> unpainted, {
    required bool unchanged,
  }) {
    final rootElement = WidgetsBinding.instance.rootElement;
    if (rootElement == null) return true;
    var inks = cache.inks;
    if (!unchanged ||
        inks == null ||
        !identical(cache.rootElement, rootElement) ||
        inks.any((e) => !e.mounted || e.widget is! Ink)) {
      final found = <Element>[];
      final budget = max(40000, renderNodes * 6);
      final stack = <Element>[rootElement];
      void push(Element c) => stack.add(c);
      var n = 0;
      while (stack.isNotEmpty) {
        if (++n > budget) return false;
        final e = stack.removeLast();
        // A subtree that paints nothing holds no Ink that paints.
        if (e is RenderObjectElement && unpainted[e.renderObject] == true) {
          continue;
        }
        if (e.widget is Ink) found.add(e);
        e.visitChildElements(push);
      }
      inks = cache.inks = found;
      cache.rootElement = rootElement;
    }
    for (final e in inks) {
      final d = (e.widget as Ink).decoration;
      if (d == null || !_mayPaintImage(d)) continue;
      final ro = e.renderObject;
      if (ro is RenderBox && ro.attached && ro.hasSize && _painted(ro, root)) {
        final r = _paintRect(ro, root);
        if (r != null && !r.isEmpty) out.add(r);
      }
    }
    return true;
  }

  /// Whether every ancestor up to [root] paints [o] (as `InkFeature`
  /// checks before it paints).
  static bool _painted(RenderObject o, RenderObject root) {
    var node = o;
    while (!identical(node, root)) {
      final parent = node.parent;
      if (parent == null) return false;
      if (parent is RenderIndexedStack) {
        RenderObject? shown;
        parent.visitChildrenForSemantics((c) => shown = c);
        if (!identical(shown, node)) return false;
      } else if (!parent.paintsChild(node)) {
        return false;
      }
      node = parent;
    }
    return true;
  }

  /// [o]'s painted area in [root] coordinates (boxes: their size; slivers:
  /// their paint bounds).
  static Rect? _paintRect(RenderObject o, RenderObject root) {
    final Rect local;
    if (o is RenderBox) {
      local = Offset.zero & o.size;
    } else if (o is RenderSliver) {
      local = o.paintBounds;
    } else {
      return null;
    }
    final m = identical(o, root) ? Matrix4.identity() : o.getTransformTo(root);
    return MatrixUtils.transformRect(m, local);
  }

  // Decorations ------------------------------------------------------------

  /// Image-free decoration types learned from the live tree: the edge
  /// shadow Flutter's Cupertino page transition (also Material routes on iOS
  /// and macOS) wraps every page in. Learned through public widget types,
  /// so it holds with `--obfuscate` too.
  static final Set<Type> _imageFree = {};
  static final Map<Type, int> _learnedAt = {};

  /// True when [d] may paint an image. Box and shape decorations: only with
  /// an image. Known image-free framework decorations: never. Any other
  /// decoration type is masked over its own area (fail closed).
  static bool _mayPaintImage(Decoration d) {
    switch (d) {
      case BoxDecoration(:final image):
        return image != null;
      case ShapeDecoration(:final image):
        return image != null;
      case UnderlineTabIndicator() || FlutterLogoDecoration():
        return false;
    }
    final t = d.runtimeType;
    if (_imageFree.contains(t)) return false;
    _learnImageFree(t);
    return !_imageFree.contains(t);
  }

  static void _learnImageFree(Type t) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _learnedAt[t];
    if (last != null && now - last < 5000) return;
    _learnedAt[t] = now;
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return;
    var seen = 0;
    void inTransition(Element e, int depth) {
      if (depth > 8) return;
      final w = e.widget;
      if (w is DecoratedBoxTransition) {
        _imageFree.add(w.decoration.value.runtimeType);
        return;
      }
      e.visitChildElements((c) => inTransition(c, depth + 1));
    }

    void walk(Element e) {
      if (seen++ > 50000) return;
      if (e.widget is CupertinoPageTransition) {
        e.visitChildElements((c) => inTransition(c, 0));
      }
      e.visitChildElements(walk);
    }

    try {
      walk(root);
    } catch (_) {}
  }

  static bool _masks(RenderObject o) =>
      o is RenderParagraph ||
      o is RenderEditable ||
      o is RenderImage ||
      o is TextureBox ||
      o is PlatformViewRenderBox ||
      o is RenderDarwinPlatformView ||
      o is RenderErrorBox ||
      o is RenderBugCapsuleMask ||
      (o is RenderDecoratedBox && _mayPaintImage(o.decoration)) ||
      (o is RenderDecoratedSliver && _mayPaintImage(o.decoration));
}

class _InkCache {
  List<RenderObject> seen = const [];
  List<Element>? inks;
  Element? rootElement;
}
