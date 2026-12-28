// SPDX-License-Identifier: GPL-3.0-only
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'connection.dart';

typedef ConnectionInput = ({String value, String? signalProfile});

/// A single input at a time keeps the field and actions usable above a
/// landscape keyboard. Only the pairing variant can select a coordinator.
class ConnectionDialog extends StatefulWidget {
  const ConnectionDialog.address({super.key}) : inspectSignal = null;
  const ConnectionDialog.pairing({super.key, required this.inspectSignal});

  final Future<String?> Function(String)? inspectSignal;

  @override
  State<ConnectionDialog> createState() => _ConnectionDialogState();
}

class _ConnectionDialogState extends State<ConnectionDialog> {
  final _input = TextEditingController();
  final _profile = TextEditingController();
  bool _importing = false, _checking = false;
  String? _server, _error;

  bool get _pairing => widget.inspectSignal != null;

  @override
  void dispose() {
    _input.dispose();
    _profile.dispose();
    super.dispose();
  }

  void _changeSignal() {
    setState(() {
      _error = null;
      _importing = !_importing && _server == null;
      _server = null;
      _profile.clear();
    });
  }

  Future<void> _paste() async {
    ClipboardData? data;
    try {
      data = await Clipboard.getData(Clipboard.kTextPlain);
    } on PlatformException {
      if (mounted && _importing && !_checking) {
        setState(() => _error = '无法读取剪贴板，请长按输入框粘贴。');
      }
      return;
    }
    if (!mounted || !_importing || _checking) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty || text.length > 16384) {
      setState(() => _error = '请先复制完整的 client.json（最多 16 KB）。');
      return;
    }
    _profile.text = text;
    setState(() => _error = null);
  }

  Future<void> _submit() async {
    if (_checking) return;
    if (_importing) {
      final json = _profile.text.trim();
      if (json.isEmpty ||
          json.length > 16384 ||
          utf8.encode(json).length > 16384) {
        setState(() => _error = '请粘贴完整的 client.json（最多 16 KB）。');
        return;
      }
      setState(() => _checking = true);
      final server = await widget.inspectSignal!(json);
      if (!mounted) return;
      setState(() {
        _checking = false;
        if (server == null || server.isEmpty) {
          _error = '配置无效，请核对 HTTPS 地址、STUN 地址和证书指纹。';
          return;
        }
        _error = null;
        _server = server;
        _importing = false;
      });
      return;
    }
    final value = _input.text.trim();
    if (_pairing && ConnectionController.normalizePairCode(value) == null) {
      setState(() => _error = '请输入电脑显示的 8 位配对码。');
      return;
    }
    if (value.isEmpty) {
      setState(() => _error = '请输入电脑的局域网 IPv4 地址。');
      return;
    }
    Navigator.pop<ConnectionInput>(context, (
      value: value,
      signalProfile: _server == null ? null : _profile.text.trim(),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final title = _importing
        ? '导入自建信令'
        : _pairing
            ? '通过配对码跨网连接'
            : '输入电脑 IP';
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: LayoutBuilder(builder: (context, size) {
          final compact = size.maxHeight < 360 ||
              size.maxHeight < MediaQuery.textScalerOf(context).scale(300);
          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
                16, compact ? 10 : 22, 16, compact ? 0 : 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!compact) ...[
                  Text(title, style: Theme.of(context).textTheme.titleLarge),
                  if (_pairing) ...[
                    const SizedBox(height: 8),
                    Text(_importing
                        ? '请粘贴与电脑端相同的公开配置 client.json。不要粘贴服务器私钥。'
                        : '输入电脑显示的 8 位一次性配对码，2 分钟内有效。授权成功后，信令选择仅保存到这台电脑。'),
                  ],
                  const SizedBox(height: 18),
                ],
                if (_pairing && !_importing && !compact) ...[
                  Text(_server == null ? '官方信令' : '自建信令 · $_server'),
                  const SizedBox(height: 12),
                ],
                TextField(
                  key: ValueKey(_importing),
                  controller: _importing ? _profile : _input,
                  autofocus: true,
                  readOnly: _checking,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  smartQuotesType: SmartQuotesType.disabled,
                  smartDashesType: SmartDashesType.disabled,
                  textCapitalization: _pairing && !_importing
                      ? TextCapitalization.characters
                      : TextCapitalization.none,
                  keyboardType: _importing
                      ? TextInputType.multiline
                      : _pairing
                          ? TextInputType.text
                          : const TextInputType.numberWithOptions(
                              decimal: true),
                  maxLines: _importing ? (compact ? 2 : 4) : 1,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(
                    isDense: compact,
                    labelText: _importing
                        ? '公开配置 client.json'
                        : !_pairing
                            ? '电脑的局域网 IPv4 地址'
                            : compact
                                ? '8 位跨网配对码 · ${_server ?? "官方信令"}'
                                : '8 位跨网配对码',
                    hintText: _pairing && !_importing ? 'ABCD-EFGH' : null,
                    errorText: _error,
                    errorMaxLines: 3,
                  ),
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => _submit(),
                ),
                if (!compact) const SizedBox(height: 12),
                OverflowBar(
                  alignment: MainAxisAlignment.end,
                  children: [
                    if (_importing)
                      TextButton(
                          onPressed: _checking ? null : _paste,
                          child: const Text('粘贴'))
                    else if (_pairing)
                      TextButton(
                        onPressed: _changeSignal,
                        child: Text(_server == null ? '使用自建信令' : '恢复官方信令'),
                      ),
                    TextButton(
                      onPressed: _checking
                          ? null
                          : _importing
                              ? _changeSignal
                              : () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                    TextButton(
                      onPressed: _checking ? null : _submit,
                      child: Text(_importing ? '导入' : '连接'),
                    ),
                  ],
                ),
              ],
            ),
          );
        }),
      ),
    );
  }
}
