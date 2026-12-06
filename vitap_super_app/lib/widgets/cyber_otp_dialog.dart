import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import '../config/app_theme.dart';
import '../services/error_formatter.dart';

/// A custom curve for realistic shake animation on invalid OTP input
class _ShakeCurve extends Curve {
  const _ShakeCurve();

  @override
  double transform(double t) {
    return sin(t * pi * 4);
  }
}

/// Cyber / fintech OTP verification dialog supporting VTOP alphanumeric + symbol codes
/// (e.g. `f=mMM$?M4p`) with 1-tap copy/paste and lifecycle clipboard detection.
class CyberOtpDialog extends StatefulWidget {
  final String title;
  final String subtitle;
  final String? accountTag;
  final Future<String?> Function(String otp)? onVerify;
  final Future<String?> Function()? onResend;
  final VoidCallback? onCancel;
  final bool autoSubmit;

  const CyberOtpDialog({
    super.key,
    this.title = "Enter verification code",
    this.subtitle = "We sent a verification code to verify your session.",
    this.accountTag,
    this.onVerify,
    this.onResend,
    this.onCancel,
    this.autoSubmit = false,
  });

  /// Normalize copied or typed OTP text: strip whitespace while preserving
  /// case sensitivity and special symbols (such as `=`, `$`, `?`).
  static String normalizeOtp(String raw) {
    return raw.trim().replaceAll(RegExp(r'\s+'), '');
  }

  /// Extract a likely VTOP OTP token from raw clipboard text.
  /// Handles spaced email formats like `"f = m M M $ ? M 4 p"`, compact tokens
  /// like `"f=mMM$?M4p"`, and multi-line email snippets containing an OTP line.
  static String? extractClipboardCandidate(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    // Inspect each line cleanly so selecting around the email box still isolates the OTP
    final lines = trimmed.split(RegExp(r'[\r\n]+'));
    for (final line in lines) {
      final candidateLine = line.trim();
      if (candidateLine.isEmpty) continue;
      final lower = candidateLine.toLowerCase();
      if (lower.contains('http://') || lower.contains('https://') || lower.contains('://')) {
        continue;
      }

      // 1. Spaced single characters copied directly from email (e.g. "f = m M M $ ? M 4 p")
      final spacedSingleCharRe = RegExp(r'^[\x21-\x7E](?:\s+[\x21-\x7E]){3,23}$');
      if (spacedSingleCharRe.hasMatch(candidateLine)) {
        final joined = candidateLine.replaceAll(RegExp(r'\s+'), '');
        if (joined.length >= 4 && joined.length <= 24) {
          return joined;
        }
      }

      // 2. Single non-whitespace printable ASCII token (e.g. "f=mMM$?M4p" or "123456")
      final compactRe = RegExp(r'^[\x21-\x7E]{4,24}$');
      if (compactRe.hasMatch(candidateLine)) {
        // Avoid auto-suggesting plain English header words like "Expires" or "Regards,"
        final hasMixedOrSymbolOrDigit =
            RegExp(r'[0-9=!\$?@#%&*+\-_~^]').hasMatch(candidateLine) ||
            (RegExp(r'[A-Z]').hasMatch(candidateLine) && RegExp(r'[a-z]').hasMatch(candidateLine));
        if (hasMixedOrSymbolOrDigit) {
          return candidateLine;
        }
      }
    }
    return null;
  }

  @override
  State<CyberOtpDialog> createState() => _CyberOtpDialogState();
}

class _CyberOtpDialogState extends State<CyberOtpDialog>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final TextEditingController _otpController = TextEditingController();
  final FocusNode _focusNode = FocusNode();

  late AnimationController _shakeController;
  late Animation<double> _shakeAnimation;

  bool _isLoading = false;
  String? _errorMessage;
  String? _infoMessage;
  int _resendCountdown = 30;
  Timer? _resendTimer;
  bool _canResend = false;
  bool _hasClipboardCode = false;
  String? _clipboardCandidate;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _shakeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _shakeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _shakeController, curve: const _ShakeCurve()),
    );

    _startResendTimer();
    _checkClipboard();

    _focusNode.addListener(_onFocusChanged);
    _otpController.addListener(_onTextChanged);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _showKeyboard();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Refresh clipboard automatically when user switches back from Gmail/Mail app
    if (state == AppLifecycleState.resumed && mounted) {
      _checkClipboard();
    }
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _showKeyboard() {
    if (!_focusNode.hasFocus) {
      _focusNode.requestFocus();
    }
    _otpController.selection = TextSelection.fromPosition(
      TextPosition(offset: _otpController.text.length),
    );
    try {
      SystemChannels.textInput.invokeMethod('TextInput.show');
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _focusNode.removeListener(_onFocusChanged);
    _otpController.removeListener(_onTextChanged);
    _otpController.dispose();
    _focusNode.dispose();
    _shakeController.dispose();
    _resendTimer?.cancel();
    super.dispose();
  }

  void _startResendTimer() {
    _resendTimer?.cancel();
    setState(() {
      _resendCountdown = 30;
      _canResend = false;
    });

    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_resendCountdown > 1) {
        setState(() {
          _resendCountdown--;
        });
      } else {
        setState(() {
          _resendCountdown = 0;
          _canResend = true;
        });
        timer.cancel();
      }
    });
  }

  Future<void> _checkClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text ?? '';
      final candidate = CyberOtpDialog.extractClipboardCandidate(text);
      if (candidate != null && candidate.isNotEmpty && mounted) {
        setState(() {
          _hasClipboardCode = true;
          _clipboardCandidate = candidate;
        });
      }
    } catch (_) {}
  }

  void _applyPastedText(String pasted) {
    _otpController.value = TextEditingValue(
      text: pasted,
      selection: TextSelection.collapsed(offset: pasted.length),
    );
    setState(() {
      _hasClipboardCode = false;
      _errorMessage = null;
      _infoMessage = "Code pasted — verify or tap Verify Code";
    });
    HapticFeedback.selectionClick();
  }

  Future<void> _pasteFromClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text ?? '';
      final smart = CyberOtpDialog.extractClipboardCandidate(raw);
      final normalized = smart ?? CyberOtpDialog.normalizeOtp(raw);

      if (normalized.isEmpty) {
        if (mounted) {
          setState(() {
            _infoMessage = null;
            _errorMessage = "Clipboard is empty. Copy the code from your email and tap Paste again.";
          });
        }
        return;
      }

      final clamped = normalized.length > 32 ? normalized.substring(0, 32) : normalized;
      if (mounted) {
        _applyPastedText(clamped);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _errorMessage = "Could not read from clipboard. You can long-press the box and tap Paste.";
        });
      }
    }
  }

  Future<void> _copyToClipboard() async {
    final code = CyberOtpDialog.normalizeOtp(_otpController.text);
    if (code.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: code));
      if (mounted) {
        setState(() {
          _errorMessage = null;
          _infoMessage = "Code copied to clipboard";
        });
        HapticFeedback.selectionClick();
      }
    } catch (_) {}
  }

  void _clearCode() {
    _otpController.clear();
    setState(() {
      _errorMessage = null;
      _infoMessage = null;
    });
    _showKeyboard();
  }

  void _onTextChanged() {
    if (_errorMessage != null || _infoMessage != null) {
      setState(() {
        _errorMessage = null;
        _infoMessage = null;
      });
    } else {
      setState(() {});
    }
  }

  Future<void> _handleVerify() async {
    final code = CyberOtpDialog.normalizeOtp(_otpController.text);
    if (code.length < 4) {
      setState(() {
        _infoMessage = null;
        _errorMessage = "Please enter or paste the complete verification code from your email.";
      });
      _shakeController.forward(from: 0.0);
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _infoMessage = null;
    });

    if (widget.onVerify != null) {
      try {
        final error = await widget.onVerify!(code);
        if (!mounted) return;
        if (error != null && error.isNotEmpty) {
          setState(() {
            _isLoading = false;
            _errorMessage = error;
          });
          _shakeController.forward(from: 0.0);
          HapticFeedback.mediumImpact();
        } else {
          setState(() => _isLoading = false);
        }
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _isLoading = false;
          _errorMessage = ErrorFormatter.format(
            e,
            fallback: "Could not verify the OTP right now. Please check the code and try again.",
          );
        });
        _shakeController.forward(from: 0.0);
        HapticFeedback.heavyImpact();
      }
    } else {
      Navigator.of(context).pop(code);
    }
  }

  Future<void> _handleResend() async {
    if (!_canResend || _isLoading) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _infoMessage = null;
    });

    if (widget.onResend != null) {
      try {
        final error = await widget.onResend!();
        if (!mounted) return;
        setState(() => _isLoading = false);
        if (error != null) {
          setState(() => _errorMessage = error);
        } else {
          _startResendTimer();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF0F172A),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              content: const Row(
                children: [
                  Icon(Icons.check_circle_outline, color: Color(0xFF38BDF8), size: 20),
                  SizedBox(width: 10),
                  Expanded(child: Text("A fresh verification code has been sent")),
                ],
              ),
            ),
          );
        }
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _isLoading = false;
          _errorMessage = "Could not resend code. Please try again.";
        });
      }
    } else {
      setState(() => _isLoading = false);
      _startResendTimer();
    }
  }

  @override
  Widget build(BuildContext context) {
    final currentCode = _otpController.text;
    final hasText = currentCode.isNotEmpty;

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final primary = theme.colorScheme.primary;
    final isDefaultPrimary = primary == AppColors.primary || primary.computeLuminance() > 0.18;
    final gradientColors = isDefaultPrimary
        ? const [Color(0xFF172554), Color(0xFF3B5998)]
        : [primary, primary.withValues(alpha: 0.85)];
    final focusGlowColor = primary;

    final cardBg = isDark ? const Color(0xFF0F1218) : Colors.white;
    final cardBorder = isDark
        ? (_errorMessage != null
            ? const Color(0xFFEF4444).withValues(alpha: 0.5)
            : const Color(0xFF262C38))
        : (_errorMessage != null
            ? const Color(0xFFEF4444).withValues(alpha: 0.6)
            : const Color(0xFFE2E8F0));
    final titleColor = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A);
    final subtitleColor = isDark ? const Color(0xFFA0AEC0) : const Color(0xFF475569);
    final badgeBg = isDark ? const Color(0xFF141923) : const Color(0xFFF1F5F9);
    final badgeBorder = isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0);
    final badgeTextColor = isDark ? const Color(0xFFA0AEC0) : const Color(0xFF475569);
    final hintColor = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final tipColor = isDark ? const Color(0xFF7D8A9E) : const Color(0xFF64748B);
    final fieldBg = isDark ? const Color(0xFF141923) : const Color(0xFFF8FAFC);
    final fieldBorder = _errorMessage != null
        ? const Color(0xFFEF4444)
        : _focusNode.hasFocus
            ? focusGlowColor
            : (isDark ? const Color(0xFF262C38) : const Color(0xFFCBD5E1));
    final inputTextColor = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A);

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
      child: Center(
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: AnimatedBuilder(
            animation: _shakeAnimation,
            builder: (context, child) {
              return Transform.translate(
                offset: Offset(_shakeAnimation.value * 10, 0),
                child: child,
              );
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _showKeyboard,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 420),
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: cardBorder, width: 1.5),
                  boxShadow: [
                    BoxShadow(
                      color: isDark
                          ? Colors.black.withValues(alpha: 0.7)
                          : Colors.black.withValues(alpha: 0.12),
                      blurRadius: 40,
                      spreadRadius: 4,
                      offset: const Offset(0, 12),
                    ),
                    BoxShadow(
                      color: focusGlowColor.withValues(alpha: isDark ? 0.08 : 0.04),
                      blurRadius: 24,
                      spreadRadius: 2,
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // SECURITY CHECK badge
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: badgeBorder, width: 1),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.verified_user_outlined,
                            size: 13,
                            color: focusGlowColor,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            "SECURITY CHECK",
                            style: GoogleFonts.inter(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 2.0,
                              color: badgeTextColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Title
                    Text(
                      widget.title,
                      textAlign: TextAlign.center,
                      style: GoogleFonts.inter(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: titleColor,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 8),

                    // Subtitle
                    Text(
                      widget.accountTag != null
                          ? "Enter or paste the verification code sent to ${widget.accountTag}."
                          : widget.subtitle,
                      textAlign: TextAlign.center,
                      style: GoogleFonts.inter(
                        fontSize: 13,
                        height: 1.4,
                        color: subtitleColor,
                      ),
                    ),
                    const SizedBox(height: 22),

                    // Visible monospace text + symbol OTP input box
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: fieldBg,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: fieldBorder,
                          width: _focusNode.hasFocus ? 1.8 : 1.2,
                        ),
                        boxShadow: _focusNode.hasFocus
                            ? [
                                BoxShadow(
                                  color: focusGlowColor.withValues(alpha: 0.22),
                                  blurRadius: 14,
                                  spreadRadius: 1,
                                ),
                              ]
                            : null,
                      ),
                      child: TextField(
                        controller: _otpController,
                        focusNode: _focusNode,
                        keyboardType: TextInputType.text,
                        textCapitalization: TextCapitalization.none,
                        autocorrect: false,
                        enableSuggestions: false,
                        smartDashesType: SmartDashesType.disabled,
                        smartQuotesType: SmartQuotesType.disabled,
                        enableInteractiveSelection: true,
                        textInputAction: TextInputAction.done,
                        textAlign: TextAlign.center,
                        autofocus: true,
                        style: GoogleFonts.jetBrainsMono(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.8,
                          color: inputTextColor,
                        ),
                        cursorColor: focusGlowColor,
                        decoration: InputDecoration(
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          errorBorder: InputBorder.none,
                          disabledBorder: InputBorder.none,
                          filled: false,
                          counterText: "",
                          hintText: "Enter or paste code",
                          hintStyle: GoogleFonts.inter(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 0.2,
                            color: tipColor,
                          ),
                          contentPadding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        inputFormatters: [
                          FilteringTextInputFormatter.deny(RegExp(r'\s')),
                          LengthLimitingTextInputFormatter(32),
                        ],
                        onTap: _showKeyboard,
                        onSubmitted: (_) => _handleVerify(),
                      ),
                    ),
                    const SizedBox(height: 12),

                    // Copy / Paste / Clear action buttons
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _actionPill(
                          icon: Icons.content_paste_go_rounded,
                          label: "Paste Code",
                          color: focusGlowColor,
                          onTap: _isLoading ? null : _pasteFromClipboard,
                        ),
                        if (hasText)
                          _actionPill(
                            icon: Icons.copy_rounded,
                            label: "Copy",
                            color: subtitleColor,
                            onTap: _isLoading ? null : _copyToClipboard,
                          ),
                        if (hasText)
                          _actionPill(
                            icon: Icons.close_rounded,
                            label: "Clear",
                            color: subtitleColor,
                            onTap: _isLoading ? null : _clearCode,
                          ),
                      ],
                    ),

                    // Smart 1-tap suggestion chip when clipboard already holds a VTOP code
                    if (_hasClipboardCode &&
                        _clipboardCandidate != null &&
                        _clipboardCandidate != currentCode) ...[
                      const SizedBox(height: 10),
                      InkWell(
                        onTap: () => _applyPastedText(_clipboardCandidate!),
                        borderRadius: BorderRadius.circular(16),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                          decoration: BoxDecoration(
                            color: focusGlowColor.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: focusGlowColor.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.auto_fix_high_rounded, size: 14, color: focusGlowColor),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  "Use clipboard: $_clipboardCandidate",
                                  overflow: TextOverflow.ellipsis,
                                  style: GoogleFonts.jetBrainsMono(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: focusGlowColor,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),

                    // Helper hint: case-sensitive
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: hintColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            "Case-sensitive (letters, numbers & symbols)",
                            textAlign: TextAlign.center,
                            style: GoogleFonts.inter(
                              fontSize: 11.5,
                              color: hintColor,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      "Tip: Copy directly from your VTOP email & tap Paste Code (spaces are removed automatically).",
                      textAlign: TextAlign.center,
                      style: GoogleFonts.inter(
                        fontSize: 11,
                        color: tipColor,
                        fontStyle: FontStyle.italic,
                      ),
                    ),

                    // Info banner (e.g. "Code pasted")
                    if (_infoMessage != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: focusGlowColor.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: focusGlowColor.withValues(alpha: 0.3)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.check_circle_outline_rounded, size: 16, color: focusGlowColor),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                _infoMessage!,
                                style: GoogleFonts.inter(
                                  fontSize: 12,
                                  color: isDark ? const Color(0xFFBAE6FD) : titleColor,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],

                    // Error banner
                    if (_errorMessage != null) ...[
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEF4444).withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: const Color(0xFFEF4444).withValues(alpha: 0.35),
                          ),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.error_outline_rounded,
                              size: 18,
                              color: Color(0xFFEF4444),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _errorMessage!,
                                style: GoogleFonts.inter(
                                  fontSize: 12,
                                  color: isDark ? const Color(0xFFFCA5A5) : const Color(0xFFB91C1C),
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 22),

                    // Primary Verify Button
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          gradient: LinearGradient(
                            colors: gradientColors,
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: gradientColors.first.withValues(alpha: 0.35),
                              blurRadius: 16,
                              spreadRadius: 1,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: ElevatedButton(
                          onPressed: _isLoading ? null : _handleVerify,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.transparent,
                            foregroundColor: Colors.white,
                            shadowColor: Colors.transparent,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                          child: _isLoading
                              ? const SizedBox(
                                  height: 20,
                                  width: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.2,
                                    color: Colors.white,
                                  ),
                                )
                              : Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    const Icon(Icons.lock_open_rounded, size: 18),
                                    const SizedBox(width: 8),
                                    Text(
                                      "Verify Code",
                                      style: GoogleFonts.inter(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: 0.2,
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),

                    // Footer Row: Cancel & Resend Code
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: () {
                            if (widget.onCancel != null) {
                              widget.onCancel!();
                            } else {
                              Navigator.of(context).pop(null);
                            }
                          },
                          child: Text(
                            "Cancel",
                            style: GoogleFonts.inter(
                              color: subtitleColor,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        Flexible(
                          child: TextButton.icon(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: _canResend && !_isLoading ? _handleResend : null,
                            icon: Icon(
                              Icons.refresh_rounded,
                              size: 15,
                              color: _canResend
                                  ? focusGlowColor
                                  : (isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8)),
                            ),
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                _canResend
                                    ? "Resend Code"
                                    : "Resend in ${_resendCountdown}s",
                                style: GoogleFonts.inter(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: _canResend
                                      ? focusGlowColor
                                      : (isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8)),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _actionPill({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: color.withValues(alpha: 0.28)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 5),
            Text(
              label,
              style: GoogleFonts.inter(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
