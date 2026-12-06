import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:vitap_super_app/widgets/cyber_otp_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String clipboardText = '';
  final List<MethodCall> clipboardCalls = <MethodCall>[];

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    clipboardText = '';
    clipboardCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      clipboardCalls.add(call);
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': clipboardText};
      }
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        clipboardText = (args?['text'] ?? '').toString();
        return null;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  group('CyberOtpDialog static helpers', () {
    test('normalizeOtp removes whitespace while keeping case and symbols', () {
      expect(
        CyberOtpDialog.normalizeOtp('  f = m M M \$ ? M 4 p  '),
        equals(r'f=mMM$?M4p'),
      );
      expect(
        CyberOtpDialog.normalizeOtp('\tAbCd12!@\n'),
        equals('AbCd12!@'),
      );
      expect(
        CyberOtpDialog.normalizeOtp('123456'),
        equals('123456'),
      );
    });

    test('extractClipboardCandidate parses spaced email OTP and multi-line mail', () {
      expect(
        CyberOtpDialog.extractClipboardCandidate(r'f = m M M $ ? M 4 p'),
        equals(r'f=mMM$?M4p'),
      );
      expect(
        CyberOtpDialog.extractClipboardCandidate(
          'YOUR ONE-TIME PASSWORD\n'
          r'f = m M M $ ? M 4 p'
          '\nExpires in 3 minutes',
        ),
        equals(r'f=mMM$?M4p'),
      );
      expect(
        CyberOtpDialog.extractClipboardCandidate(r'f=mMM$?M4p'),
        equals(r'f=mMM$?M4p'),
      );
    });

    test('extractClipboardCandidate ignores URLs and plain prose', () {
      expect(
        CyberOtpDialog.extractClipboardCandidate(
          'https://vtop.vitap.ac.in/vtop/login',
        ),
        isNull,
      );
      expect(
        CyberOtpDialog.extractClipboardCandidate(
          'Please do not reply to this email message.',
        ),
        isNull,
      );
    });
  });

  group('CyberOtpDialog widget', () {
    testWidgets(
      'renders alphanumeric/symbol input, paste button, and disables autocorrect',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CyberOtpDialog(
                  onVerify: (_) async => null,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('SECURITY CHECK'), findsOneWidget);
        expect(find.text('Enter verification code'), findsOneWidget);
        expect(
          find.text('We sent a verification code to verify your session.'),
          findsOneWidget,
        );
        expect(
          find.text('Case-sensitive (letters, numbers & symbols)'),
          findsOneWidget,
        );
        expect(find.text('Paste Code'), findsOneWidget);
        expect(find.text('Verify Code'), findsOneWidget);

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.keyboardType, TextInputType.text);
        expect(textField.textCapitalization, TextCapitalization.none);
        expect(textField.autocorrect, isFalse);
        expect(textField.enableSuggestions, isFalse);
        expect(textField.enableInteractiveSelection, isTrue);
      },
    );

    testWidgets(
      'strips spaces, preserves exact case & symbols, and verifies on button tap',
      (tester) async {
        String? verifiedOtp;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CyberOtpDialog(
                  onVerify: (otp) async {
                    verifiedOtp = otp;
                    return null;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.enterText(
          find.byType(TextField),
          r'f = m M M $ ? M 4 p',
        );
        await tester.pump();

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.controller?.text, equals(r'f=mMM$?M4p'));

        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Clear'), findsOneWidget);

        // Does not auto-submit while typing unless Verify Code is tapped.
        expect(verifiedOtp, isNull);

        await tester.ensureVisible(find.text('Verify Code'));
        await tester.tap(find.text('Verify Code'));
        await tester.pumpAndSettle();

        expect(verifiedOtp, equals(r'f=mMM$?M4p'));
      },
    );

    testWidgets(
      'supports 1-tap Paste Code, Copy, and Clear controls',
      (tester) async {
        clipboardText = r'  f = m M M $ ? M 4 p  ';

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CyberOtpDialog(
                  onVerify: (_) async => null,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.ensureVisible(find.text('Paste Code'));
        await tester.tap(find.text('Paste Code'));
        await tester.pump();

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.controller?.text, equals(r'f=mMM$?M4p'));

        clipboardText = '';
        await tester.ensureVisible(find.text('Copy'));
        await tester.tap(find.text('Copy'));
        await tester.pump();

        expect(clipboardText, equals(r'f=mMM$?M4p'));

        await tester.ensureVisible(find.text('Clear'));
        await tester.tap(find.text('Clear'));
        await tester.pump();

        expect(textField.controller?.text, isEmpty);
      },
    );

    testWidgets(
      'rejects codes shorter than 4 characters before calling onVerify',
      (tester) async {
        String? verifiedOtp;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CyberOtpDialog(
                  onVerify: (otp) async {
                    verifiedOtp = otp;
                    return null;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.enterText(find.byType(TextField), 'a1=');
        await tester.pump();

        await tester.ensureVisible(find.text('Verify Code'));
        await tester.tap(find.text('Verify Code'));
        await tester.pump();

        expect(verifiedOtp, isNull);
      },
    );
  });
}
