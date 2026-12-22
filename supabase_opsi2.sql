-- Party Jukebox Opsi 2 Migration:
-- Atomic queue (jukebox_queue), atomic activity logs (jukebox_logs),
-- anti-double-skip RPCs, RLS read-only for anon Realtime, and backfill from jukebox_rooms.

-- 1. Atomic Queue Table
CREATE TABLE IF NOT EXISTS public.jukebox_queue (
  id TEXT PRIMARY KEY,
  room_id TEXT NOT NULL REFERENCES public.jukebox_rooms(id) ON DELETE CASCADE,
  video_id TEXT NOT NULL,
  title TEXT NOT NULL,
  artist TEXT NOT NULL DEFAULT '',
  thumbnail TEXT NOT NULL DEFAULT '',
  song_duration INTEGER NOT NULL DEFAULT 0,
  added_by TEXT NOT NULL DEFAULT 'Host',
  added_at BIGINT NOT NULL,
  upvotes INTEGER NOT NULL DEFAULT 0,
  voted_users JSONB NOT NULL DEFAULT '[]'::jsonb,
  position BIGINT NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_jukebox_queue_room_order
  ON public.jukebox_queue (room_id, upvotes DESC, position ASC, added_at ASC);

-- 2. Atomic Activity Logs Table
CREATE TABLE IF NOT EXISTS public.jukebox_logs (
  id TEXT PRIMARY KEY,
  room_id TEXT NOT NULL REFERENCES public.jukebox_rooms(id) ON DELETE CASCADE,
  user_name TEXT NOT NULL,
  action TEXT NOT NULL,
  details TEXT NOT NULL DEFAULT '',
  timestamp BIGINT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_jukebox_logs_room_ts
  ON public.jukebox_logs (room_id, timestamp DESC);

-- 3. Atomic Enqueue RPC (serializes position assignment per room)
CREATE OR REPLACE FUNCTION public.jukebox_enqueue_item(
  p_id TEXT,
  p_room_id TEXT,
  p_video_id TEXT,
  p_title TEXT,
  p_artist TEXT,
  p_thumbnail TEXT,
  p_song_duration INTEGER,
  p_added_by TEXT,
  p_added_at BIGINT
)
RETURNS public.jukebox_queue
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_next_pos BIGINT;
  v_row public.jukebox_queue;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('q:' || p_room_id));

  SELECT COALESCE(MAX(position), 0) + 1000
    INTO v_next_pos
    FROM public.jukebox_queue
   WHERE room_id = p_room_id;

  INSERT INTO public.jukebox_queue (
    id, room_id, video_id, title, artist, thumbnail,
    song_duration, added_by, added_at, upvotes, voted_users, position
  )
  VALUES (
    p_id, p_room_id, p_video_id, p_title, COALESCE(p_artist, ''), COALESCE(p_thumbnail, ''),
    COALESCE(p_song_duration, 0), COALESCE(p_added_by, 'Host'), p_added_at, 0, '[]'::jsonb, v_next_pos
  )
  ON CONFLICT (id) DO UPDATE SET
    title = EXCLUDED.title,
    song_duration = EXCLUDED.song_duration
  RETURNING * INTO v_row;

  RETURN v_row;
END;
$$;

-- 4. Atomic Pop Next Track RPC (prevents double-skip & stale advances)
CREATE OR REPLACE FUNCTION public.jukebox_pop_next_track(
  p_room_id TEXT,
  p_expected_video_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_current_vid TEXT;
  v_popped public.jukebox_queue;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('adv:' || p_room_id));

  SELECT data->'currentSong'->>'videoId'
    INTO v_current_vid
    FROM public.jukebox_rooms
   WHERE id = p_room_id
     FOR UPDATE;

  IF p_expected_video_id IS NOT NULL AND p_expected_video_id <> '' AND v_current_vid IS NOT NULL AND v_current_vid <> '' AND v_current_vid <> p_expected_video_id THEN
    RETURN jsonb_build_object(
      'status', 'stale',
      'current_video_id', v_current_vid
    );
  END IF;

  SELECT *
    INTO v_popped
    FROM public.jukebox_queue
   WHERE room_id = p_room_id
   ORDER BY upvotes DESC, position ASC, added_at ASC
   LIMIT 1
     FOR UPDATE SKIP LOCKED;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'empty');
  END IF;

  DELETE FROM public.jukebox_queue WHERE id = v_popped.id;

  RETURN jsonb_build_object(
    'status', 'popped',
    'item', jsonb_build_object(
      'id', v_popped.id,
      'videoId', v_popped.video_id,
      'title', v_popped.title,
      'artist', v_popped.artist,
      'thumbnail', v_popped.thumbnail,
      'songDuration', v_popped.song_duration,
      'addedBy', v_popped.added_by,
      'addedAt', v_popped.added_at,
      'upvotes', v_popped.upvotes,
      'votedUsers', v_popped.voted_users
    )
  );
END;
$$;

-- 5. Atomic Upvote Toggle RPC
CREATE OR REPLACE FUNCTION public.jukebox_toggle_upvote(
  p_room_id TEXT,
  p_video_id TEXT,
  p_user TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_row public.jukebox_queue;
  v_users JSONB;
  v_has_voted BOOLEAN;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('q:' || p_room_id));

  SELECT *
    INTO v_row
    FROM public.jukebox_queue
   WHERE room_id = p_room_id AND video_id = p_video_id
   ORDER BY position ASC, added_at ASC
   LIMIT 1
     FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('found', false);
  END IF;

  v_users := COALESCE(v_row.voted_users, '[]'::jsonb);
  IF v_users @> to_jsonb(p_user) THEN
    SELECT COALESCE(jsonb_agg(elem), '[]'::jsonb)
      INTO v_users
      FROM jsonb_array_elements_text(v_users) AS elem
     WHERE elem <> p_user;
    v_has_voted := false;
  ELSE
    v_users := v_users || to_jsonb(p_user);
    v_has_voted := true;
  END IF;

  UPDATE public.jukebox_queue
     SET voted_users = v_users,
         upvotes = jsonb_array_length(v_users)
   WHERE id = v_row.id
   RETURNING * INTO v_row;

  RETURN jsonb_build_object(
    'found', true,
    'votes', v_row.upvotes,
    'hasVoted', v_has_voted,
    'title', v_row.title
  );
END;
$$;

-- 6. Atomic Reorder Queue RPC
CREATE OR REPLACE FUNCTION public.jukebox_reorder_queue(
  p_room_id TEXT,
  p_ordered_ids TEXT[]
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_idx INTEGER;
  v_id TEXT;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('q:' || p_room_id));
  IF p_ordered_ids IS NULL THEN
    RETURN;
  END IF;
  FOR v_idx IN 1..array_length(p_ordered_ids, 1) LOOP
    v_id := p_ordered_ids[v_idx];
    UPDATE public.jukebox_queue
       SET position = v_idx * 1000
     WHERE id = v_id AND room_id = p_room_id;
  END LOOP;
END;
$$;

-- 6b. Atomic Player Sync RPC (only updates elapsed/startedAt/duration if videoId still matches)
CREATE OR REPLACE FUNCTION public.jukebox_sync_player(
  p_room_id TEXT,
  p_video_id TEXT,
  p_elapsed DOUBLE PRECISION,
  p_started_at BIGINT,
  p_duration INTEGER
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  UPDATE public.jukebox_rooms
     SET data = jsonb_set(
           jsonb_set(
             jsonb_set(
               data,
               '{currentSong,elapsedSeconds}',
               to_jsonb(p_elapsed)
             ),
             '{currentSong,startedAt}',
             to_jsonb(p_started_at)
           ),
           '{currentSong,songDuration}',
           CASE
             WHEN p_duration > 0 THEN to_jsonb(p_duration)
             ELSE COALESCE(data->'currentSong'->'songDuration', '215'::jsonb)
           END
         ),
         updated_at = now()
   WHERE id = p_room_id
     AND data->'currentSong'->>'videoId' = p_video_id;
END;
$$;

-- 6c. Atomic Partial Room Patch RPC (prevents heartbeat/presence/volume from overwriting currentSong)
CREATE OR REPLACE FUNCTION public.jukebox_patch_room_data(
  p_room_id TEXT,
  p_patch JSONB
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  UPDATE public.jukebox_rooms
     SET data = COALESCE(data, '{}'::jsonb) || COALESCE(p_patch, '{}'::jsonb),
         updated_at = now()
   WHERE id = p_room_id;
END;
$$;

-- 7. Backfill existing rooms' partyQueue and activityLogs
INSERT INTO public.jukebox_queue (
  id, room_id, video_id, title, artist, thumbnail,
  song_duration, added_by, added_at, upvotes, voted_users, position
)
SELECT
  COALESCE(NULLIF(elem.value->>'id', ''), r.id || '-' || elem.ordinality::text),
  r.id,
  COALESCE(elem.value->>'videoId', ''),
  COALESCE(elem.value->>'title', 'Unknown Title'),
  COALESCE(elem.value->>'artist', ''),
  COALESCE(elem.value->>'thumbnail', ''),
  COALESCE(NULLIF(elem.value->>'songDuration', '')::integer, 0),
  COALESCE(elem.value->>'addedBy', 'Host'),
  COALESCE(NULLIF(elem.value->>'addedAt', '')::bigint, (EXTRACT(EPOCH FROM now()) * 1000)::bigint),
  COALESCE(NULLIF(elem.value->>'upvotes', '')::integer, 0),
  COALESCE(elem.value->'votedUsers', '[]'::jsonb),
  elem.ordinality * 1000
FROM public.jukebox_rooms r,
LATERAL jsonb_array_elements(COALESCE(r.data->'partyQueue', '[]'::jsonb)) WITH ORDINALITY AS elem(value, ordinality)
WHERE COALESCE(elem.value->>'videoId', '') <> ''
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.jukebox_logs (
  id, room_id, user_name, action, details, timestamp
)
SELECT
  COALESCE(NULLIF(elem.value->>'id', ''), r.id || '-log-' || elem.ordinality::text),
  r.id,
  COALESCE(elem.value->>'user', elem.value->>'dj', 'System'),
  COALESCE(elem.value->>'action', elem.value->>'type', 'info'),
  COALESCE(elem.value->>'details', ''),
  COALESCE(NULLIF(elem.value->>'timestamp', '')::bigint, (EXTRACT(EPOCH FROM now()) * 1000)::bigint)
FROM public.jukebox_rooms r,
LATERAL jsonb_array_elements(COALESCE(r.data->'activityLogs', '[]'::jsonb)) WITH ORDINALITY AS elem(value, ordinality)
ON CONFLICT (id) DO NOTHING;

-- 8. Row Level Security: allow anon SELECT for Supabase Realtime only (writes use service_role)
ALTER TABLE public.jukebox_rooms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.jukebox_queue ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.jukebox_logs ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='jukebox_rooms' AND policyname='jukebox_rooms_anon_select') THEN
    CREATE POLICY jukebox_rooms_anon_select ON public.jukebox_rooms FOR SELECT TO anon, authenticated USING (true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='jukebox_queue' AND policyname='jukebox_queue_anon_select') THEN
    CREATE POLICY jukebox_queue_anon_select ON public.jukebox_queue FOR SELECT TO anon, authenticated USING (true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='jukebox_logs' AND policyname='jukebox_logs_anon_select') THEN
    CREATE POLICY jukebox_logs_anon_select ON public.jukebox_logs FOR SELECT TO anon, authenticated USING (true);
  END IF;
END $$;

-- 9. Enable Supabase Realtime publication for all 3 tables
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='jukebox_rooms') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.jukebox_rooms;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='jukebox_queue') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.jukebox_queue;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='jukebox_logs') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.jukebox_logs;
  END IF;
END $$;
