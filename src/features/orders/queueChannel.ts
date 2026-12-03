import type { RealtimeChannel } from "@supabase/supabase-js";
import { supabase } from "../../lib/supabaseClient";

const leaving = new Map<string, Promise<unknown>>();

export function subscribeQueueChannel(
  topic: string,
  register: (channel: RealtimeChannel) => RealtimeChannel,
  setConnected: (connected: boolean) => void,
) {
  let stopped = false;
  let channel: RealtimeChannel | undefined;

  // The SDK reuses channels with the same topic while a leave is still in flight.
  void (async () => {
    await leaving.get(topic);
    if (stopped) return;
    channel = register(
      supabase.channel(topic, topic.startsWith("lag:fulfillment:") ? { config: { private: true } } : undefined),
    );
    channel.subscribe((status) => setConnected(status === "SUBSCRIBED"));
  })().catch(() => setConnected(false));

  return () => {
    stopped = true;
    if (!channel) return;
    const done = supabase.removeChannel(channel).catch(() => undefined);
    leaving.set(topic, done);
    void done.then(() => {
      if (leaving.get(topic) === done) leaving.delete(topic);
    });
  };
}
