import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

Widget host(Widget child) => MaterialApp(
      home: Scaffold(body: Center(child: child)),
    );

void main() {
  group('AppButton metrics (style unification)', () {
    testWidgets('normal height 52, small height 44, both >= 44 touch',
        (tester) async {
      await tester.pumpWidget(host(Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppButton(text: 'Normal', onPressed: () {}),
          AppButton(
            text: 'Small',
            small: true,
            variant: AppButtonVariant.secondary,
            onPressed: () {},
          ),
          AppButton(
            text: 'Danger',
            small: true,
            variant: AppButtonVariant.danger,
            icon: TIGlyph.trash,
            onPressed: () {},
          ),
        ],
      )));
      await tester.pump();
      final sizes = tester
          .widgetList(find.byType(AppButton))
          .map((w) => tester.getSize(find.byWidget(w)))
          .toList();
      expect(sizes[0].height, T.hButton);
      expect(sizes[0].height, 52);
      expect(sizes[1].height, T.hButtonSmall);
      expect(sizes[1].height, 44);
      expect(sizes[2].height, 44);
      for (final s in sizes) {
        expect(s.height, greaterThanOrEqualTo(T.minTouch));
        expect(s.width, greaterThanOrEqualTo(T.minTouch));
      }
      // Unmount so the primary sheen ticker is disposed.
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('wrappers delegate with identical metrics', (tester) async {
      await tester.pumpWidget(host(Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FireButton(text: 'Fire', small: true, onPressed: () {}),
          GhostButton(text: 'Ghost', small: true, onPressed: () {}),
          PressButton(text: 'Press', small: true, onPressed: () {}),
          DangerButton(text: 'Danger', small: true, onPressed: () {}),
          PillButton(text: 'Pill', selected: true, onTap: () {}),
          const DonePill(),
        ],
      )));
      await tester.pump();
      for (final type in [
        FireButton,
        GhostButton,
        PressButton,
        DangerButton,
        PillButton,
        DonePill,
      ]) {
        expect(tester.getSize(find.byType(type)).height, 44,
            reason: '$type must be 44 high like AppButton small');
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('tap fires once; disabled does not fire', (tester) async {
      var taps = 0;
      await tester.pumpWidget(host(Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppButton(
            text: 'Tap',
            variant: AppButtonVariant.secondary,
            onPressed: () => taps++,
          ),
          const AppButton(
            text: 'Off',
            variant: AppButtonVariant.secondary,
            onPressed: null,
          ),
        ],
      )));
      await tester.tap(find.text('Tap'));
      await tester.pump();
      expect(taps, 1);
      await tester.tap(find.text('Off'));
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('dialogActions: Cancel first, equal width, 44 high',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: AlertDialog(
            title: const Text('T'),
            content: const Text('Body'),
            actions: dialogActions(
              cancel: 'Cancel',
              confirm: 'OK',
              onCancel: () {},
              onConfirm: () {},
            ),
          ),
        ),
      ));
      await tester.pump();
      final buttons = find.byType(AppButton);
      expect(buttons, findsNWidgets(2));
      final first = tester.getSize(buttons.first);
      final second = tester.getSize(buttons.last);
      expect(first.width, second.width);
      expect(first.height, 44);
      expect(second.height, 44);
      expect(
        tester.getTopLeft(find.text('Cancel')).dx,
        lessThan(tester.getTopLeft(find.text('OK')).dx),
      );
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('palette tokens', () {
    test('only the unified palette values', () {
      expect(T.bg, const Color(0xFF0B0B0D));
      expect(T.card, const Color(0xFF141418));
      expect(T.surface, T.card);
      expect(T.fire, const Color(0xFFE11D1D));
      expect(T.burgundy, const Color(0xFF7A0C12));
      expect(T.lightRed, const Color(0xFFFF4D4D));
      expect(T.text, const Color(0xFFF5F5F7));
      expect(T.muted, const Color(0xFF9A9AA3));
      expect(T.rButton, 20);
      expect(T.rCard, 24);
      expect(T.rSheet, 28);
      expect(T.rPill, 999);
      expect(T.hInput, 52);
      expect(T.hListRow, 64);
      expect(T.hBottomBar, 92);
      expect(T.iconSize, 24);
      expect(T.avatar, 44);
      expect(T.avatarLarge, 56);
    });
  });
}
