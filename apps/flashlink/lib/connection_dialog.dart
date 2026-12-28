// SPDX-License-Identifier: GPL-3.0-only
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

typedef PairSignal = ({String server, String json});

/// Address entry and custom signal import both need to fit above a landscape
/// keyboard. Only the latter accepts a multiline public configuration.
class ConnectionDialog extends StatefulWidget {
  const ConnectionDialog.address({super.key}) : inspectSignal = null;
  const ConnectionDialog.signal({super.key, required this.inspectSignal});

  final Future<String?> Function(String)? inspectSignal;

  @override
  State<ConnectionDialog> createState() => _ConnectionDialogState();
}

class _ConnectionDialogState extends State<ConnectionDialog> {
  final _input = TextEditingController();
  bool _checking = false;
  String? _error;

  bool get _importing => widget.inspectSignal != null;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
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
    _input.text = text;
    setState(() => _error = null);
  }

  Future<void> _submit() async {
    if (_checking) return;
    if (_importing) {
      final json = _input.text.trim();
      if (json.isEmpty ||
          json.length > 16384 ||
          utf8.encode(json).length > 16384) {
        setState(() => _error = '请粘贴完整的 client.json（最多 16 KB）。');
        return;
      }
      setState(() => _checking = true);
      final server = await widget.inspectSignal!(json);
      if (!mounted) return;
      if (server == null || server.isEmpty) {
        setState(() {
          _checking = false;
          _error = '配置无效，请核对 HTTPS 地址、STUN 地址和证书指纹。';
        });
        return;
      }
      Navigator.pop<PairSignal>(context, (server: server, json: json));
      return;
    }
    final value = _input.text.trim();
    if (value.isEmpty) {
      setState(() => _error = '请输入电脑的局域网 IPv4 地址。');
      return;
    }
    Navigator.pop<String>(context, value);
  }

  @override
  Widget build(BuildContext context) {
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
                  Text(_importing ? '导入自建信令' : '输入电脑 IP',
                      style: Theme.of(context).textTheme.titleLarge),
                  if (_importing) ...[
                    const SizedBox(height: 8),
                    const Text('请粘贴与电脑端相同的公开配置 client.json。不要粘贴服务器私钥。'),
                  ],
                  const SizedBox(height: 18),
                ],
                TextField(
                  controller: _input,
                  autofocus: true,
                  readOnly: _checking,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  smartQuotesType: SmartQuotesType.disabled,
                  smartDashesType: SmartDashesType.disabled,
                  keyboardType: _importing
                      ? TextInputType.multiline
                      : const TextInputType.numberWithOptions(decimal: true),
                  maxLines: _importing ? (compact ? 2 : 4) : 1,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(
                    isDense: compact,
                    labelText:
                        _importing ? '公开配置 client.json' : '电脑的局域网 IPv4 地址',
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
                          child: const Text('粘贴')),
                    TextButton(
                      onPressed:
                          _checking ? null : () => Navigator.pop(context),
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
