// Nabd example: the device id, the permission prompt, tags, and every tap/arrival logged on screen.
// Nabd.start is in native code (ios/NabdExample/AppDelegate.swift, android/.../MainApplication.kt).
import React, { useEffect, useState } from 'react';
import { Button, ScrollView, StyleSheet, Text, View } from 'react-native';
import { Nabd, NabdError } from '@trynabd/react-native';

export default function App() {
  const [log, setLog] = useState<string[]>([]);
  const add = (line: string) => setLog((l) => [line, ...l].slice(0, 40));
  const tryIt = (f: () => Promise<unknown>) => () =>
    f().then(
      (r) => add(`ok ${r === undefined ? '' : JSON.stringify(r)}`),
      (e) => add(e instanceof NabdError ? `error ${e.code} (${e.status})` : `error ${String(e)}`),
    );

  useEffect(() => {
    const subs = [
      Nabd.onOpened((o) => add(`opened ${o.messageId} ${o.url ?? ''} ${o.actionId ?? ''}`)),
      Nabd.onReceived((o) => add(`received ${o.messageId}`)),
      Nabd.onLoginNeeded(() => add('login needed')),
    ];
    Nabd.deviceId().then((id) => add(`device ${id ?? '(not registered yet)'}`));
    return () => subs.forEach((s) => s.remove());
  }, []);

  return (
    <View style={styles.screen}>
      <Text style={styles.title}>Nabd example</Text>
      <Button title="Ask for permission" onPress={tryIt(() => Nabd.promptForPermission())} />
      <Button title="Permission" onPress={tryIt(() => Nabd.permission())} />
      <Button title="Device id" onPress={tryIt(() => Nabd.deviceId())} />
      <Button title="Tag plan=pro" onPress={tryIt(() => Nabd.setTags({ plan: 'pro' }))} />
      <Button title="Tags synced?" onPress={tryIt(() => Nabd.tagsSynced())} />
      <ScrollView style={styles.log}>
        {log.map((l, i) => (
          <Text key={i} style={styles.line}>
            {l}
          </Text>
        ))}
      </ScrollView>
    </View>
  );
}

const styles = StyleSheet.create({
  screen: { flex: 1, paddingTop: 64, paddingHorizontal: 16, gap: 8 },
  title: { fontSize: 22, fontWeight: '600', marginBottom: 8 },
  log: { flex: 1, marginTop: 12 },
  line: { fontFamily: 'Menlo', fontSize: 12, paddingVertical: 2 },
});
