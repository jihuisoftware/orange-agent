import 'package:flutter/material.dart';

// The native window test must never open a real user's journal or model.
void main() {
  runApp(const MaterialApp(home: Scaffold(body: Text('窗口生命周期测试'))));
}
