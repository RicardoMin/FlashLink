// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.text.InputType;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Button;
import android.widget.Toast;

final class FlashLinkWanSettings {
    static final String ROUTE = "dev.flashlink.connectionRoute";
    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences("flashlink-wan-routes", Context.MODE_PRIVATE);
    }

    static FlashLinkWanAddress address(Context context, String id, int port) {
        String value = prefs(context).getString("address-" + id, "");
        return value.isEmpty() ? null : FlashLinkWanAddress.parse(value, port);
    }

    static void record(Context context, String id, String route) {
        if (id != null && route != null) prefs(context).edit().putString("last-" + id, route).apply();
    }

    static void copyDiagnostic(Context context, String id) {
        String report = FlashLinkWanDiagnostics.latest(context, id);
        ClipboardManager clipboard = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        if (clipboard != null && !report.isEmpty()) {
            clipboard.setPrimaryClip(ClipData.newPlainText("FlashLink 跨网连接诊断", report));
            Toast.makeText(context, "已复制跨网连接诊断", Toast.LENGTH_SHORT).show();
        }
    }

    static void show(Activity activity, String id) {
        SharedPreferences prefs = prefs(activity);
        String key = "address-" + id;
        String previous = prefs.getString(key, "");
        String last = prefs.getString("last-" + id, null);
        AlertDialog.Builder builder = FlashLinkDesign.dialogBuilder(activity, false);
        EditText field = new EditText(builder.getContext());
        field.setSingleLine();
        field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        field.setHint("例如 pc.example.org:47989");
        field.setText(previous);
        field.setSelection(previous.length());
        LinearLayout layout = new LinearLayout(builder.getContext());
        layout.setOrientation(LinearLayout.VERTICAL);
        int pad = FlashLinkDesign.dp(activity, 24);
        layout.setPadding(pad, 0, pad, 0);
        layout.addView(field, new LinearLayout.LayoutParams(-1, -2));
        if (!FlashLinkWanDiagnostics.latest(activity, id).isEmpty()) {
            Button copy = new Button(builder.getContext());
            copy.setText("复制最近跨网诊断");
            copy.setOnClickListener(v -> copyDiagnostic(activity, id));
            layout.addView(copy, new LinearLayout.LayoutParams(-1, -2));
        }
        String help = "通常保持自动即可。已配置端口映射的用户可填写公网 IP 或域名，省略端口时沿用上次的主机端口。";
        AlertDialog dialog = builder.setTitle("高级连接设置")
                .setMessage(last == null ? help : "上次连接：" + last + "\n\n" + help)
                .setView(layout).setNegativeButton("取消", null)
                .setNeutralButton("恢复自动", (d, w) -> prefs.edit().remove(key).apply())
                .setPositiveButton("保存", null).create();
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String value = field.getText().toString().trim();
            if (value.isEmpty()) prefs.edit().remove(key).apply();
            else {
                try { FlashLinkWanAddress.parse(value, 47989); }
                catch (IllegalArgumentException e) { field.setError(e.getMessage()); return; }
                prefs.edit().putString(key, value).apply();
            }
            dialog.dismiss();
        }));
        dialog.show();
    }
}
