// SPDX-License-Identifier: GPL-3.0-only
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'connection.dart';
import 'connection_dialog.dart';
import 'design.dart';

/// Keep the route alive while Android authorizes the PC. A rejected one-time
/// code returns here without losing the user's choice of signaling service.
class PairingPage extends StatefulWidget {
  const PairingPage({super.key, required this.controller});
  final ConnectionController controller;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  PairSignal? _signal;
  String? _error;
  bool _sending = false;

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _clear() {
    setState(() {
      _input.clear();
      _error = null;
    });
  }

  Future<void> _changeSignal() async {
    _focus.unfocus();
    if (_signal != null) {
      setState(() => _signal = null);
      return;
    }
    final signal = await showDialog<PairSignal>(
        context: context,
        builder: (_) => ConnectionDialog.signal(
            inspectSignal: widget.controller.inspectPairSignal));
    if (mounted && signal != null) setState(() => _signal = signal);
  }

  Future<void> _paste() async {
    final before = _input.value;
    String? value;
    try {
      value = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } on PlatformException {
      if (mounted && !_sending) {
        setState(() => _error = '无法读取剪贴板，请长按输入框粘贴。');
      }
      return;
    }
    if (!mounted || _sending || before.text != _input.text) return;
    final code = ConnectionController.normalizePairCode(value ?? '');
    setState(() {
      if (code == null) {
        _error = '请复制完整的 8 位配对码，不含 0、1、I、O。';
      } else {
        _error = null;
        _input.value = TextEditingValue(
            text: code, selection: const TextSelection.collapsed(offset: 8));
      }
    });
  }

  TextEditingValue _format(TextEditingValue old, TextEditingValue next) {
    final code = ConnectionController.pairCodePrefix(next.text);
    if (code == null) {
      setState(() => _error = '请输入 8 位字母或数字，不含 0、1、I、O。');
      return old;
    }
    int position(int offset) => offset < 0
        ? code.length
        : ConnectionController.pairCodePrefix(next.text.substring(0, offset))!
            .length;
    return TextEditingValue(
        text: code,
        selection: TextSelection(
            baseOffset: position(next.selection.baseOffset),
            extentOffset: position(next.selection.extentOffset)));
  }

  Future<void> _submit() async {
    if (_sending || _error != null) return;
    final code = ConnectionController.normalizePairCode(_input.text);
    if (code == null) {
      setState(() => _error = '请输入电脑显示的 8 位配对码。');
      return;
    }
    _focus.unfocus();
    setState(() {
      _sending = true;
      _input.clear();
    });
    final error = await widget.controller
        .connectPairCode(code, signalProfile: _signal?.json);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _sending = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    final styles = Theme.of(context).textTheme;
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(builder: (context, size) {
          final short = size.maxHeight < 240;
          final compact = size.maxHeight < 500 ||
              MediaQuery.viewInsetsOf(context).bottom > 0;
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 490),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(18, short ? 4 : 8, 18, 8),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!short)
                        Row(children: [
                          BackButton(
                              onPressed: () => Navigator.of(context).pop()),
                          const SizedBox(width: 4),
                          Expanded(
                              child: Text('跨网配对', style: styles.titleMedium)),
                        ]),
                      if (!compact) ...[
                        const SizedBox(height: 20),
                        const _PairIllustration(),
                        const SizedBox(height: 30),
                        Text('输入 8 位配对码', style: styles.headlineSmall),
                        const SizedBox(height: 10),
                        Text(
                            '在电脑上打开 FlashLink，前往「本机被控」生成配对码。配对码仅可使用一次，2 分钟内有效。',
                            style: TextStyle(color: p.muted, height: 1.6)),
                        const SizedBox(height: 22),
                      ],
                      KeyedSubtree(
                          key: const ValueKey('code'),
                          child: _codeField(context)),
                      if (_error != null)
                        Semantics(
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 5),
                            child: Text(_error!,
                                style:
                                    TextStyle(color: p.danger, fontSize: 13)),
                          ),
                        ),
                      if (!short) ...[
                        Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton.icon(
                                  onPressed: _sending ? null : _paste,
                                  icon: const Icon(Icons.content_paste_rounded,
                                      size: 16),
                                  label: const Text('粘贴')),
                              TextButton(
                                  onPressed: _sending ? null : _clear,
                                  child: const Text('清空')),
                            ]),
                        SizedBox(height: compact ? 0 : 12),
                      ],
                      Row(children: [
                        if (short)
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: const Text('取消'),
                          ),
                        Expanded(
                          child: FilledButton(
                            onPressed: _sending ||
                                    _error != null ||
                                    _input.text.length != 8
                                ? null
                                : _submit,
                            child: Text(_sending ? '正在连接…' : '下一步'),
                          ),
                        ),
                      ]),
                      SizedBox(height: compact ? 8 : 36),
                      Center(
                          child: Text(
                              _signal == null
                                  ? '官方信令'
                                  : '自建信令 · ${_signal!.server}',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: p.muted, fontSize: 13))),
                      Center(
                          child: TextButton.icon(
                              onPressed: _sending ? null : _changeSignal,
                              icon: const Icon(Icons.public, size: 16),
                              label:
                                  Text(_signal == null ? '使用自建信令' : '恢复官方信令'))),
                    ]),
              ),
            ),
          );
        }),
      ),
    );
  }

  // A single native text field preserves selection, paste and hardware keys.
  // Only the eight background cells are decorative.
  Widget _codeField(BuildContext context) {
    final p = FlPalette.of(context);
    return LayoutBuilder(builder: (context, box) {
      final pitch = (box.maxWidth - 4) / 8;
      final fontSize = MediaQuery.textScalerOf(context)
          .scale(22)
          .clamp(10.0, (pitch * .78).clamp(10.0, 32.0));
      final style = TextStyle(
          fontFamily: FlTheme.monoFontFamily,
          fontFamilyFallback: FlTheme.monoFontFamilyFallback,
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          color: p.ink);
      final measure = TextPainter(
          text: TextSpan(text: 'A', style: style),
          textDirection: TextDirection.ltr)
        ..layout();
      final spacing = pitch - measure.width;
      final inset = ((52 - measure.height) / 2).clamp(0.0, 26.0);
      measure.dispose();
      return Semantics(
        label: '8 位跨网配对码',
        child: SizedBox(
          height: 52,
          child: Stack(fit: StackFit.expand, children: [
            ListenableBuilder(
                listenable: Listenable.merge([_focus, _input]),
                builder: (context, _) {
                  final active = _input.selection.extentOffset.clamp(0, 7);
                  return Row(children: [
                    for (var i = 0; i < 8; i++)
                      Expanded(
                        child: Container(
                          margin: EdgeInsets.only(
                              left: i == 4 ? 6 : 2, right: i == 3 ? 6 : 2),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                              color: p.surface,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                  color: _focus.hasFocus && active == i
                                      ? p.actionText
                                      : p.outline)),
                          child: i >= _input.text.length && !_focus.hasFocus
                              ? ColoredBox(
                                  color: p.outline,
                                  child: const SizedBox(width: 10, height: 2))
                              : null,
                        ),
                      ),
                  ]);
                }),
            MediaQuery.withNoTextScaling(
                child: TextField(
              controller: _input,
              focusNode: _focus,
              readOnly: _sending,
              textAlignVertical: TextAlignVertical.center,
              cursorColor: p.actionText,
              cursorHeight: fontSize,
              textDirection: TextDirection.ltr,
              keyboardType: TextInputType.text,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              smartQuotesType: SmartQuotesType.disabled,
              smartDashesType: SmartDashesType.disabled,
              textCapitalization: TextCapitalization.characters,
              textInputAction: TextInputAction.done,
              inputFormatters: [TextInputFormatter.withFunction(_format)],
              style: style.copyWith(letterSpacing: spacing),
              decoration: InputDecoration(
                  border: InputBorder.none,
                  filled: false,
                  isCollapsed: true,
                  contentPadding: EdgeInsets.fromLTRB(2, inset, 2, 0)),
              onChanged: (_) => setState(() => _error = null),
              onSubmitted: (_) => _submit(),
            )),
          ]),
        ),
      );
    });
  }
}

class _PairIllustration extends StatelessWidget {
  const _PairIllustration();

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    Widget screen(double w, double h, Widget child) => Container(
        width: w,
        height: h,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: p.surface,
          border: Border.all(width: 1.8, color: p.actionText),
          borderRadius: BorderRadius.circular(9),
        ),
        child: child);
    return ExcludeSemantics(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Column(children: [
            screen(96, 62, const FlBrandMark(size: 36)),
            ColoredBox(
                color: p.actionText,
                child: const SizedBox(height: 8, width: 2)),
            ColoredBox(
                color: p.actionText,
                child: const SizedBox(height: 2, width: 34)),
          ]),
          Icon(Icons.more_horiz_rounded, color: p.actionText),
          CircleAvatar(
              radius: 18,
              backgroundColor: p.buttonBg,
              child: Icon(Icons.key_rounded, color: p.buttonFg, size: 22)),
          Icon(Icons.more_horiz_rounded, color: p.actionText),
          screen(42, 78, Icon(Icons.check_rounded, color: p.actionText)),
        ]),
      ),
    );
  }
}
