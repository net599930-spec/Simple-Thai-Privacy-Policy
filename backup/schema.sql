


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "extensions";






COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."ai_lookup_refund"("p_user" "uuid", "p_kind" "text" DEFAULT 'word'::"text") RETURNS "void"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  update public.ai_lookup_usage
    set count = greatest(count - 1, 0)
    where user_id = p_user and kind = p_kind
      and day = (now() at time zone 'utc')::date;
$$;


ALTER FUNCTION "public"."ai_lookup_refund"("p_user" "uuid", "p_kind" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."ai_lookup_take"("p_user" "uuid", "p_limit" integer, "p_kind" "text" DEFAULT 'word'::"text") RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_count int;
begin
  insert into public.ai_lookup_usage as u (user_id, day, kind, count)
  values (p_user, (now() at time zone 'utc')::date, p_kind, 1)
  on conflict (user_id, day, kind) do update
    set count = u.count + 1
    where u.count < p_limit
  returning u.count into v_count;
  if v_count is not null and v_count > p_limit then
    -- (only possible with p_limit < 1)
    update public.ai_lookup_usage
      set count = count - 1
      where user_id = p_user and kind = p_kind
        and day = (now() at time zone 'utc')::date;
    return null;
  end if;
  return v_count;
end;
$$;


ALTER FUNCTION "public"."ai_lookup_take"("p_user" "uuid", "p_limit" integer, "p_kind" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_tag"("p_tag_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;

  delete from tag_definitions     where tag_id = p_tag_id;  -- links to word meanings
  delete from tag_sentences       where tag_id = p_tag_id;  -- links to sentences
  delete from tag_stories         where tag_id = p_tag_id;  -- links to stories
  delete from tag_groups          where group_id = p_tag_id or unit_id = p_tag_id;
  delete from user_tag_completion where tag_id = p_tag_id;  -- users' "done" marks
  delete from user_unit_bookmarks where tag_id = p_tag_id;  -- users' unit bookmarks
  delete from tags                where id = p_tag_id;
end;
$$;


ALTER FUNCTION "public"."delete_tag"("p_tag_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  insert into public.users (id, email, display_name, created_at)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name'),
    now()
  )
  on conflict (id) do nothing;
  return new;
end;
$$;


ALTER FUNCTION "public"."handle_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_user_email_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
    UPDATE public.users SET email = NEW.email WHERE id = NEW.id;
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."handle_user_email_update"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."has_premium"("p_user_id" "uuid" DEFAULT "auth"."uid"()) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select
    -- Only about yourself (admins may check anyone).
    (p_user_id = auth.uid() or public.is_admin())
    and (
      coalesce((select is_admin from public.users where id = p_user_id), false)
      or exists (
        select 1 from public.user_entitlements e
        where e.user_id = p_user_id
          and e.entitlement = 'premium'
          and e.is_active
          and (e.is_lifetime or e.expires_at is null or e.expires_at > now())
      )
    );
$$;


ALTER FUNCTION "public"."has_premium"("p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."increment_version"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
    NEW.version := OLD.version + 1;
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."increment_version"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(
    (select is_admin from public.users where id = auth.uid()),
    false
  );
$$;


ALTER FUNCTION "public"."is_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."merge_user_word"("p_user_word_id" "uuid") RETURNS "uuid"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
declare
  v_user_word public.user_words;
  v_word_id   uuid;
  v_phonetic  text;
begin
  select * into v_user_word
  from public.user_words
  where id = p_user_word_id and user_id = auth.uid();
  if not found then
    return null;
  end if;

  select w.id, w.phonetic into v_word_id, v_phonetic
  from public.words w
  where w.thai = v_user_word.thai;
  if v_word_id is null then
    return null;
  end if;

  update public.user_definitions
  set word_id = v_word_id,
      user_word_id = null,
      updated_at = now()
  where user_word_id = v_user_word.id and user_id = auth.uid();

  if v_user_word.phonetic is not null
     and trim(v_user_word.phonetic) <> ''
     and v_user_word.phonetic is distinct from v_phonetic then
    insert into public.user_word_phonetics (user_id, word_id, phonetic)
    values (auth.uid(), v_word_id, trim(v_user_word.phonetic))
    on conflict (user_id, word_id) do nothing;
  end if;

  delete from public.user_words where id = v_user_word.id;

  return v_word_id;
end;
$$;


ALTER FUNCTION "public"."merge_user_word"("p_user_word_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_new_feedback"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_topic text;
begin
  -- Too many? Remove the two dashes to only get bugs and AI problems:
  -- if new.kind <> 'bug' then return new; end if;

  select decrypted_secret into v_topic
    from vault.decrypted_secrets where name = 'feedback_ntfy_topic';
  if v_topic is null then return new; end if;

  -- Sent in the background, after the row is saved.
  perform net.http_post(
    url := 'https://ntfy.sh/',
    body := jsonb_build_object(
      'topic', v_topic,
      'title', case
        when new.source = 'server' and new.choice = 'ai_insufficient_quota'
          then 'AI is out of credit'
        when new.source = 'server' then 'AI lookups are failing'
        when new.kind = 'bug' then 'New bug report'
        when new.kind = 'idea' then 'New idea'
        when new.kind = 'next_feature' then 'New feature vote'
        else 'New message'
      end,
      'message', 'Simple Thai: open More > Feedback to read it.'
    ),
    timeout_milliseconds := 5000
  );
  return new;
exception when others then
  -- A notification problem must never stop feedback from being saved.
  raise warning 'notify_new_feedback: %', sqlerrm;
  return new;
end;
$$;


ALTER FUNCTION "public"."notify_new_feedback"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."popular_user_sentences"("p_limit" integer DEFAULT 100) RETURNS TABLE("thai" "text", "english" "text", "user_count" integer, "last_added_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select us.thai,
         min(us.english),
         count(distinct us.user_id)::integer,
         max(us.created_at)
  from public.user_sentences us
  where exists (select 1 from public.users u
                where u.id = auth.uid() and u.is_admin)
    and not exists (select 1 from public.sentences s where s.thai = us.thai)
  group by us.thai
  order by 3 desc, 4 desc
  limit greatest(1, least(p_limit, 1000));
$$;


ALTER FUNCTION "public"."popular_user_sentences"("p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."popular_user_words"("p_limit" integer DEFAULT 100) RETURNS TABLE("thai" "text", "user_count" integer, "last_added_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select uw.thai,
         count(distinct uw.user_id)::integer,
         max(uw.created_at)
  from public.user_words uw
  where exists (select 1 from public.users u
                where u.id = auth.uid() and u.is_admin)
    and not exists (select 1 from public.words w where w.thai = uw.thai)
  group by uw.thai
  order by 2 desc, 3 desc
  limit greatest(1, least(p_limit, 1000));
$$;


ALTER FUNCTION "public"."popular_user_words"("p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prevent_is_admin_self_elevation"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.is_admin() and new.is_admin is distinct from old.is_admin then
    new.is_admin := old.is_admin;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."prevent_is_admin_self_elevation"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."publish_component_meanings"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if tg_table_name = 'definitions' then
    if new.published and (tg_op = 'INSERT' or not old.published) then
      update public.definitions set published = true
      where not published and id in (
        select component_definition_id from public.word_components
        where compound_definition_id = new.id);
    end if;
  else
    if exists (select 1 from public.definitions d
               where d.id = new.compound_definition_id and d.published) then
      update public.definitions set published = true
      where not published and id = new.component_definition_id;
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."publish_component_meanings"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."publish_sentence_meanings"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if tg_table_name = 'sentences' then
    if new.published and (tg_op = 'INSERT' or not old.published) then
      update public.definitions set published = true
      where not published and id in (
        select definition_id from public.sentence_tokens
        where sentence_id = new.id);
    end if;
  else
    if exists (select 1 from public.sentences s
               where s.id = new.sentence_id and s.published) then
      update public.definitions set published = true
      where not published and id = new.definition_id;
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."publish_sentence_meanings"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."publish_unit"("p_tag_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can publish';
  end if;
  update public.tags set published = true where id = p_tag_id;
  update public.sentences set published = true
  where id in (select sentence_id from public.tag_sentences
               where tag_id = p_tag_id);
  update public.definitions set published = true
  where not published and id in (
    select definition_id from public.tag_definitions
    where tag_id = p_tag_id
    union
    select st.definition_id
    from public.tag_sentences ts
    join public.sentence_tokens st on st.sentence_id = ts.sentence_id
    where ts.tag_id = p_tag_id
  );
end;
$$;


ALTER FUNCTION "public"."publish_unit"("p_tag_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_item_practice"("p_items" "jsonb") RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.uid() is null then
    raise exception 'not signed in';
  end if;

  insert into user_item_practice (user_id, item_key, practiced_at)
  select auth.uid(), e.key, e.value::timestamptz
    from jsonb_each_text(p_items) as e
  on conflict (user_id, item_key) do update set
    practiced_at = greatest(user_item_practice.practiced_at, excluded.practiced_at);
end;
$$;


ALTER FUNCTION "public"."record_item_practice"("p_items" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_spelling_time"("p_item_type" "text", "p_item_id" "uuid", "p_mode" "text", "p_time_ms" integer) RETURNS integer
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
declare
  v_previous integer;
begin
  if auth.uid() is null then
    raise exception 'not signed in';
  end if;

  if p_item_type = 'word' then
    select best_time_ms into v_previous
      from user_word_spelling
     where user_id = auth.uid() and word_id = p_item_id and mode = p_mode;

    insert into user_word_spelling (user_id, word_id, mode, best_time_ms)
    values (auth.uid(), p_item_id, p_mode, p_time_ms)
    on conflict (user_id, word_id, mode) do update set
      attempts       = user_word_spelling.attempts + 1,
      last_played_at = now(),
      best_at        = case when excluded.best_time_ms < user_word_spelling.best_time_ms
                            then now() else user_word_spelling.best_at end,
      best_time_ms   = least(user_word_spelling.best_time_ms, excluded.best_time_ms);

  elsif p_item_type = 'sentence' then
    select best_time_ms into v_previous
      from user_sentence_spelling
     where user_id = auth.uid() and sentence_id = p_item_id and mode = p_mode;

    insert into user_sentence_spelling (user_id, sentence_id, mode, best_time_ms)
    values (auth.uid(), p_item_id, p_mode, p_time_ms)
    on conflict (user_id, sentence_id, mode) do update set
      attempts       = user_sentence_spelling.attempts + 1,
      last_played_at = now(),
      best_at        = case when excluded.best_time_ms < user_sentence_spelling.best_time_ms
                            then now() else user_sentence_spelling.best_at end,
      best_time_ms   = least(user_sentence_spelling.best_time_ms, excluded.best_time_ms);

  else
    raise exception 'unknown item type: %', p_item_type;
  end if;

  return v_previous;
end;
$$;


ALTER FUNCTION "public"."record_spelling_time"("p_item_type" "text", "p_item_id" "uuid", "p_mode" "text", "p_time_ms" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_bookmarked_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.bookmarked IS TRUE AND (TG_OP = 'INSERT' OR OLD.bookmarked IS DISTINCT FROM NEW.bookmarked) THEN
    NEW.bookmarked_at := now();
  ELSIF NEW.bookmarked IS FALSE THEN
    NEW.bookmarked_at := NULL;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_bookmarked_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_tag_definition_position"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.position = 0 THEN
    SELECT COALESCE(MAX(position), 0) + 1 INTO NEW.position
    FROM public.tag_definitions
    WHERE tag_id = NEW.tag_id;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_tag_definition_position"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_tag_sentence_position"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.position = 0 THEN
    SELECT COALESCE(MAX(position), 0) + 1 INTO NEW.position
    FROM public.tag_sentences
    WHERE tag_id = NEW.tag_id;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_tag_sentence_position"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_user_tag_completion_timestamps"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.completed IS TRUE AND (TG_OP = 'INSERT' OR OLD.completed IS DISTINCT FROM NEW.completed) THEN
    NEW.completed_at := now();
  ELSIF NEW.completed IS FALSE THEN
    NEW.completed_at := NULL;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_user_tag_completion_timestamps"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."touch_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."touch_updated_at"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."ai_lookup_usage" (
    "user_id" "uuid" NOT NULL,
    "day" "date" DEFAULT (("now"() AT TIME ZONE 'utc'::"text"))::"date" NOT NULL,
    "count" integer DEFAULT 0 NOT NULL,
    "kind" "text" DEFAULT 'word'::"text" NOT NULL,
    CONSTRAINT "ai_lookup_usage_count_check" CHECK (("count" >= 0)),
    CONSTRAINT "ai_lookup_usage_kind_check" CHECK (("kind" = ANY (ARRAY['word'::"text", 'sentence'::"text"])))
);


ALTER TABLE "public"."ai_lookup_usage" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."app_config" (
    "id" boolean DEFAULT true NOT NULL,
    "premium_enabled" boolean DEFAULT false NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "app_config_id_check" CHECK ("id")
);


ALTER TABLE "public"."app_config" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."audio_voice_choices" (
    "text_hash" "text" NOT NULL,
    "thai" "text" NOT NULL,
    "female_voice" "text",
    "male_voice" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."audio_voice_choices" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."characters" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "name_thai" "text",
    "avatar_url" "text",
    "color" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."characters" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."definition_relations" (
    "definition_id" "uuid" NOT NULL,
    "related_definition_id" "uuid" NOT NULL,
    "relation_type" "text" DEFAULT 'synonym'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "definition_relations_no_self" CHECK (("definition_id" <> "related_definition_id")),
    CONSTRAINT "definition_relations_relation_type_check" CHECK (("relation_type" = ANY (ARRAY['synonym'::"text", 'related'::"text", 'antonym'::"text"])))
);


ALTER TABLE "public"."definition_relations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."definitions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "word_id" "uuid" NOT NULL,
    "english" "text" NOT NULL,
    "part_of_speech" "text",
    "notes" "text",
    "version" integer DEFAULT 1 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "published" boolean DEFAULT false NOT NULL,
    "position" integer
);


ALTER TABLE "public"."definitions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."feedback" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "user_id" "uuid",
    "kind" "text" NOT NULL,
    "choice" "text",
    "message" "text",
    "source" "text" DEFAULT 'more'::"text" NOT NULL,
    "active_days" integer,
    "app_version" "text",
    "platform" "text",
    "handled" boolean DEFAULT false NOT NULL,
    "contact_email" "text",
    CONSTRAINT "feedback_app_version_check" CHECK (("char_length"("app_version") <= 50)),
    CONSTRAINT "feedback_check" CHECK ((("choice" IS NOT NULL) OR (COALESCE("char_length"(TRIM(BOTH FROM "message")), 0) > 0))),
    CONSTRAINT "feedback_choice_check" CHECK (("char_length"("choice") <= 100)),
    CONSTRAINT "feedback_contact_email_check" CHECK (("char_length"("contact_email") <= 254)),
    CONSTRAINT "feedback_kind_check" CHECK (("kind" = ANY (ARRAY['next_feature'::"text", 'bug'::"text", 'idea'::"text", 'other'::"text"]))),
    CONSTRAINT "feedback_message_check" CHECK (("char_length"("message") <= 4000)),
    CONSTRAINT "feedback_platform_check" CHECK (("char_length"("platform") <= 20)),
    CONSTRAINT "feedback_source_check" CHECK (("source" = ANY (ARRAY['round_end'::"text", 'more'::"text", 'server'::"text"])))
);


ALTER TABLE "public"."feedback" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."knowledge_levels" (
    "id" smallint NOT NULL,
    "name" "text" NOT NULL,
    "default_light_color" "text" NOT NULL,
    "default_dark_color" "text" NOT NULL
);


ALTER TABLE "public"."knowledge_levels" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."premium_testers" (
    "user_id" "uuid" NOT NULL,
    "note" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."premium_testers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."revenuecat_events" (
    "id" "text" NOT NULL,
    "user_id" "uuid",
    "type" "text" NOT NULL,
    "environment" "text",
    "payload" "jsonb" NOT NULL,
    "received_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "processed_at" timestamp with time zone,
    "error" "text"
);


ALTER TABLE "public"."revenuecat_events" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rules" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "explanation" "text" NOT NULL,
    "category" "text",
    "version" integer DEFAULT 1 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."rules" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."sentence_tokens" (
    "sentence_id" "uuid" NOT NULL,
    "position" integer NOT NULL,
    "definition_id" "uuid" NOT NULL,
    "suffix" "text" DEFAULT ''::"text" NOT NULL,
    "featured_example" boolean DEFAULT true NOT NULL,
    CONSTRAINT "sentence_tokens_position_check" CHECK (("position" >= 0))
);


ALTER TABLE "public"."sentence_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."sentences" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "thai" "text",
    "english" "text",
    "version" integer DEFAULT 1 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "phonetics" "text",
    "published" boolean DEFAULT false NOT NULL,
    "notes" "text"
);


ALTER TABLE "public"."sentences" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."stories" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "title" "text" NOT NULL,
    "title_thai" "text",
    "description" "text",
    "version" integer DEFAULT 1 NOT NULL,
    "public" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."stories" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."story_sentences" (
    "story_id" "uuid" NOT NULL,
    "sentence_id" "uuid" NOT NULL,
    "position" integer NOT NULL,
    "paragraph" integer DEFAULT 0 NOT NULL,
    "speaker_id" "uuid",
    CONSTRAINT "story_sentences_paragraph_check" CHECK (("paragraph" >= 0)),
    CONSTRAINT "story_sentences_position_check" CHECK (("position" >= 0))
);


ALTER TABLE "public"."story_sentences" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tag_definitions" (
    "tag_id" "uuid" NOT NULL,
    "definition_id" "uuid" NOT NULL,
    "position" integer DEFAULT 0 NOT NULL
);


ALTER TABLE "public"."tag_definitions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tag_groups" (
    "group_id" "uuid" NOT NULL,
    "unit_id" "uuid" NOT NULL
);


ALTER TABLE "public"."tag_groups" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tag_sentences" (
    "tag_id" "uuid" NOT NULL,
    "sentence_id" "uuid" NOT NULL,
    "position" integer DEFAULT 0 NOT NULL
);


ALTER TABLE "public"."tag_sentences" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tag_stories" (
    "tag_id" "uuid" NOT NULL,
    "story_id" "uuid" NOT NULL
);


ALTER TABLE "public"."tag_stories" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tags" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "unit_name" "text",
    "unit_order" integer,
    "primary_goal" "text",
    "description" "text",
    "published" boolean DEFAULT false NOT NULL,
    "is_group" boolean DEFAULT false NOT NULL,
    "is_premium" boolean DEFAULT false NOT NULL,
    CONSTRAINT "tags_primary_goal_check" CHECK (("primary_goal" = ANY (ARRAY['grammar'::"text", 'vocabulary'::"text"])))
);


ALTER TABLE "public"."tags" OWNER TO "postgres";


COMMENT ON COLUMN "public"."tags"."unit_name" IS 'Display name shown in the Units view. NULL = this is a plain tag, not a unit.';



COMMENT ON COLUMN "public"."tags"."unit_order" IS 'Sort order for the Units view (so "Unit 10" doesn''t sort before "Unit 2"). Only meaningful when unit_name is set.';



COMMENT ON COLUMN "public"."tags"."primary_goal" IS 'What the tag is primarily teaching. NULL = unspecified/mixed.';



COMMENT ON COLUMN "public"."tags"."description" IS 'Rich-text/HTML explanation of the tag (e.g. a grammar write-up). Sanitize before rendering — untrusted HTML stored raw is an XSS risk.';



CREATE TABLE IF NOT EXISTS "public"."user_activity_days" (
    "user_id" "uuid" NOT NULL,
    "device_id" "uuid" NOT NULL,
    "day" "date" NOT NULL,
    "practiced" integer DEFAULT 0 NOT NULL,
    "counts" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "ring_goals" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "legacy_goal" integer,
    "words_up" integer DEFAULT 0 NOT NULL,
    "words_down" integer DEFAULT 0 NOT NULL,
    "sentences_up" integer DEFAULT 0 NOT NULL,
    "sentences_down" integer DEFAULT 0 NOT NULL,
    "words_reached" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "sentences_reached" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_activity_days_practiced_check" CHECK (("practiced" >= 0))
);


ALTER TABLE "public"."user_activity_days" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_definition_knowledge" (
    "user_id" "uuid" NOT NULL,
    "definition_id" "uuid" NOT NULL,
    "rating" smallint DEFAULT 1 NOT NULL,
    "review_count" integer DEFAULT 1 NOT NULL,
    "last_reviewed_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "bookmarked" boolean DEFAULT false NOT NULL,
    "bookmarked_at" timestamp with time zone
);


ALTER TABLE "public"."user_definition_knowledge" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_definitions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "word_id" "uuid",
    "user_word_id" "uuid",
    "english" "text" NOT NULL,
    "part_of_speech" "text",
    "notes" "text",
    "position" integer,
    "rating" smallint,
    "review_count" integer DEFAULT 0 NOT NULL,
    "last_reviewed_at" timestamp with time zone,
    "bookmarked" boolean DEFAULT false NOT NULL,
    "bookmarked_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_definitions_check" CHECK ((("word_id" IS NULL) <> ("user_word_id" IS NULL))),
    CONSTRAINT "user_definitions_english_check" CHECK ((("char_length"(TRIM(BOTH FROM "english")) >= 1) AND ("char_length"(TRIM(BOTH FROM "english")) <= 500))),
    CONSTRAINT "user_definitions_notes_check" CHECK (("char_length"("notes") <= 2000)),
    CONSTRAINT "user_definitions_part_of_speech_check" CHECK (("char_length"("part_of_speech") <= 50)),
    CONSTRAINT "user_definitions_review_count_check" CHECK (("review_count" >= 0))
);


ALTER TABLE "public"."user_definitions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_entitlements" (
    "user_id" "uuid" NOT NULL,
    "entitlement" "text" DEFAULT 'premium'::"text" NOT NULL,
    "is_active" boolean DEFAULT false NOT NULL,
    "product_id" "text",
    "store" "text",
    "period_type" "text",
    "is_lifetime" boolean DEFAULT false NOT NULL,
    "purchased_at" timestamp with time zone,
    "expires_at" timestamp with time zone,
    "will_renew" boolean,
    "billing_issue_at" timestamp with time zone,
    "unsubscribed_at" timestamp with time zone,
    "environment" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."user_entitlements" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_goal_settings" (
    "user_id" "uuid" NOT NULL,
    "ring_goals" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "rings_on" "text"[] DEFAULT ARRAY['r'::"text", 's'::"text", 'k'::"text"] NOT NULL,
    "hints_count" boolean DEFAULT false NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."user_goal_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_item_practice" (
    "user_id" "uuid" NOT NULL,
    "item_key" "text" NOT NULL,
    "practiced_at" timestamp with time zone NOT NULL,
    CONSTRAINT "user_item_practice_item_key_check" CHECK (("item_key" ~ '^[ws]:'::"text"))
);


ALTER TABLE "public"."user_item_practice" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_level_colors" (
    "user_id" "uuid" NOT NULL,
    "level_id" smallint NOT NULL,
    "light_color" "text" NOT NULL,
    "dark_color" "text" NOT NULL
);


ALTER TABLE "public"."user_level_colors" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_sentence_knowledge" (
    "user_id" "uuid" NOT NULL,
    "sentence_id" "uuid" NOT NULL,
    "rating" smallint DEFAULT 1 NOT NULL,
    "review_count" integer DEFAULT 1 NOT NULL,
    "last_reviewed_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "bookmarked" boolean DEFAULT false NOT NULL,
    "bookmarked_at" timestamp with time zone
);


ALTER TABLE "public"."user_sentence_knowledge" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_sentence_spelling" (
    "user_id" "uuid" NOT NULL,
    "sentence_id" "uuid" NOT NULL,
    "mode" "text" NOT NULL,
    "best_time_ms" integer NOT NULL,
    "attempts" integer DEFAULT 1 NOT NULL,
    "best_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "last_played_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_sentence_spelling_best_time_ms_check" CHECK (("best_time_ms" > 0)),
    CONSTRAINT "user_sentence_spelling_mode_check" CHECK (("mode" = ANY (ARRAY['keyboard'::"text", 'tiles'::"text"])))
);


ALTER TABLE "public"."user_sentence_spelling" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_sentence_tokens" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "user_sentence_id" "uuid" NOT NULL,
    "position" integer NOT NULL,
    "definition_id" "uuid",
    "user_definition_id" "uuid",
    "suffix" "text" DEFAULT ''::"text" NOT NULL,
    CONSTRAINT "user_sentence_tokens_check" CHECK ((("definition_id" IS NULL) <> ("user_definition_id" IS NULL))),
    CONSTRAINT "user_sentence_tokens_position_check" CHECK (("position" >= 0)),
    CONSTRAINT "user_sentence_tokens_suffix_check" CHECK (("char_length"("suffix") <= 20))
);


ALTER TABLE "public"."user_sentence_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_sentences" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "thai" "text" NOT NULL,
    "english" "text" NOT NULL,
    "phonetics" "text",
    "notes" "text",
    "rating" smallint,
    "review_count" integer DEFAULT 0 NOT NULL,
    "last_reviewed_at" timestamp with time zone,
    "bookmarked" boolean DEFAULT false NOT NULL,
    "bookmarked_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_sentences_english_check" CHECK ((("char_length"(TRIM(BOTH FROM "english")) >= 1) AND ("char_length"(TRIM(BOTH FROM "english")) <= 1000))),
    CONSTRAINT "user_sentences_notes_check" CHECK (("char_length"("notes") <= 2000)),
    CONSTRAINT "user_sentences_phonetics_check" CHECK (("char_length"("phonetics") <= 2000)),
    CONSTRAINT "user_sentences_review_count_check" CHECK (("review_count" >= 0)),
    CONSTRAINT "user_sentences_thai_check" CHECK ((("char_length"(TRIM(BOTH FROM "thai")) >= 1) AND ("char_length"(TRIM(BOTH FROM "thai")) <= 1000)))
);


ALTER TABLE "public"."user_sentences" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_story_progress" (
    "user_id" "uuid" NOT NULL,
    "story_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'not_started'::"text" NOT NULL,
    "last_read_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_story_progress_status_check" CHECK (("status" = ANY (ARRAY['not_started'::"text", 'in_progress'::"text", 'completed'::"text"])))
);


ALTER TABLE "public"."user_story_progress" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_tag_completion" (
    "user_id" "uuid" NOT NULL,
    "tag_id" "uuid" NOT NULL,
    "completed" boolean DEFAULT false NOT NULL,
    "completed_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."user_tag_completion" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_tag_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "user_tag_id" "uuid",
    "tag_id" "uuid",
    "definition_id" "uuid",
    "user_definition_id" "uuid",
    "position" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "sentence_id" "uuid",
    "user_sentence_id" "uuid",
    CONSTRAINT "user_tag_items_check" CHECK ((("user_tag_id" IS NULL) <> ("tag_id" IS NULL))),
    CONSTRAINT "user_tag_items_one_item" CHECK ((((((("definition_id" IS NOT NULL))::integer + (("user_definition_id" IS NOT NULL))::integer) + (("sentence_id" IS NOT NULL))::integer) + (("user_sentence_id" IS NOT NULL))::integer) = 1))
);


ALTER TABLE "public"."user_tag_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_tags" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "position" integer,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_tags_name_check" CHECK ((("char_length"(TRIM(BOTH FROM "name")) >= 1) AND ("char_length"(TRIM(BOTH FROM "name")) <= 60)))
);


ALTER TABLE "public"."user_tags" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_unit_bookmarks" (
    "user_id" "uuid" NOT NULL,
    "tag_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."user_unit_bookmarks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_word_phonetics" (
    "user_id" "uuid" NOT NULL,
    "word_id" "uuid" NOT NULL,
    "phonetic" "text" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_word_phonetics_phonetic_check" CHECK ((("char_length"(TRIM(BOTH FROM "phonetic")) >= 1) AND ("char_length"(TRIM(BOTH FROM "phonetic")) <= 200)))
);


ALTER TABLE "public"."user_word_phonetics" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_word_spelling" (
    "user_id" "uuid" NOT NULL,
    "word_id" "uuid" NOT NULL,
    "mode" "text" NOT NULL,
    "best_time_ms" integer NOT NULL,
    "attempts" integer DEFAULT 1 NOT NULL,
    "best_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "last_played_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_word_spelling_best_time_ms_check" CHECK (("best_time_ms" > 0)),
    CONSTRAINT "user_word_spelling_mode_check" CHECK (("mode" = ANY (ARRAY['keyboard'::"text", 'tiles'::"text"])))
);


ALTER TABLE "public"."user_word_spelling" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_words" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "thai" "text" NOT NULL,
    "phonetic" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "user_words_phonetic_check" CHECK (("char_length"("phonetic") <= 200)),
    CONSTRAINT "user_words_thai_check" CHECK ((("char_length"(TRIM(BOTH FROM "thai")) >= 1) AND ("char_length"(TRIM(BOTH FROM "thai")) <= 200)))
);


ALTER TABLE "public"."user_words" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."users" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "email" "text",
    "display_name" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "multi_sense_strategy" "text" DEFAULT 'lowest'::"text" NOT NULL,
    "is_admin" boolean DEFAULT false NOT NULL,
    CONSTRAINT "users_multi_sense_strategy_check" CHECK (("multi_sense_strategy" = ANY (ARRAY['lowest'::"text", 'highest'::"text"])))
);


ALTER TABLE "public"."users" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."word_components" (
    "compound_definition_id" "uuid" NOT NULL,
    "position" integer NOT NULL,
    "component_definition_id" "uuid" NOT NULL,
    "suffix" "text" DEFAULT ''::"text" NOT NULL,
    CONSTRAINT "word_components_no_self" CHECK (("compound_definition_id" <> "component_definition_id")),
    CONSTRAINT "word_components_position_check" CHECK (("position" >= 0))
);


ALTER TABLE "public"."word_components" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."word_rule_application_chars" (
    "application_id" "uuid" NOT NULL,
    "char_index" integer NOT NULL,
    CONSTRAINT "word_rule_application_chars_char_index_check" CHECK (("char_index" >= 0))
);


ALTER TABLE "public"."word_rule_application_chars" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."word_rule_applications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "word_id" "uuid" NOT NULL,
    "rule_id" "uuid" NOT NULL,
    "notes" "text",
    "sort_order" integer DEFAULT 0 NOT NULL,
    "word_version" integer NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."word_rule_applications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."words" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "thai" "text" NOT NULL,
    "phonetic" "text",
    "version" integer DEFAULT 1 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."words" OWNER TO "postgres";


ALTER TABLE ONLY "public"."ai_lookup_usage"
    ADD CONSTRAINT "ai_lookup_usage_pkey" PRIMARY KEY ("user_id", "day", "kind");



ALTER TABLE ONLY "public"."app_config"
    ADD CONSTRAINT "app_config_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."audio_voice_choices"
    ADD CONSTRAINT "audio_voice_choices_pkey" PRIMARY KEY ("text_hash");



ALTER TABLE ONLY "public"."characters"
    ADD CONSTRAINT "characters_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."definition_relations"
    ADD CONSTRAINT "definition_relations_pkey" PRIMARY KEY ("definition_id", "related_definition_id", "relation_type");



ALTER TABLE ONLY "public"."definitions"
    ADD CONSTRAINT "definitions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."feedback"
    ADD CONSTRAINT "feedback_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."knowledge_levels"
    ADD CONSTRAINT "knowledge_levels_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."knowledge_levels"
    ADD CONSTRAINT "knowledge_levels_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."premium_testers"
    ADD CONSTRAINT "premium_testers_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."revenuecat_events"
    ADD CONSTRAINT "revenuecat_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rules"
    ADD CONSTRAINT "rules_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."rules"
    ADD CONSTRAINT "rules_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."sentence_tokens"
    ADD CONSTRAINT "sentence_tokens_pkey" PRIMARY KEY ("sentence_id", "position", "definition_id");



ALTER TABLE ONLY "public"."sentences"
    ADD CONSTRAINT "sentences_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stories"
    ADD CONSTRAINT "stories_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."story_sentences"
    ADD CONSTRAINT "story_sentences_pkey" PRIMARY KEY ("story_id", "position");



ALTER TABLE ONLY "public"."tag_definitions"
    ADD CONSTRAINT "tag_definitions_pkey" PRIMARY KEY ("tag_id", "definition_id");



ALTER TABLE ONLY "public"."tag_groups"
    ADD CONSTRAINT "tag_groups_pkey" PRIMARY KEY ("group_id", "unit_id");



ALTER TABLE ONLY "public"."tag_sentences"
    ADD CONSTRAINT "tag_sentences_pkey" PRIMARY KEY ("tag_id", "sentence_id");



ALTER TABLE ONLY "public"."tag_stories"
    ADD CONSTRAINT "tag_stories_pkey" PRIMARY KEY ("tag_id", "story_id");



ALTER TABLE ONLY "public"."tags"
    ADD CONSTRAINT "tags_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."tags"
    ADD CONSTRAINT "tags_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tags"
    ADD CONSTRAINT "tags_unit_name_key" UNIQUE ("unit_name");



ALTER TABLE ONLY "public"."user_activity_days"
    ADD CONSTRAINT "user_activity_days_pkey" PRIMARY KEY ("user_id", "device_id", "day");



ALTER TABLE ONLY "public"."user_definition_knowledge"
    ADD CONSTRAINT "user_definition_knowledge_pkey" PRIMARY KEY ("user_id", "definition_id");



ALTER TABLE ONLY "public"."user_definitions"
    ADD CONSTRAINT "user_definitions_id_user_id_key" UNIQUE ("id", "user_id");



ALTER TABLE ONLY "public"."user_definitions"
    ADD CONSTRAINT "user_definitions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_entitlements"
    ADD CONSTRAINT "user_entitlements_pkey" PRIMARY KEY ("user_id", "entitlement");



ALTER TABLE ONLY "public"."user_goal_settings"
    ADD CONSTRAINT "user_goal_settings_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."user_item_practice"
    ADD CONSTRAINT "user_item_practice_pkey" PRIMARY KEY ("user_id", "item_key");



ALTER TABLE ONLY "public"."user_level_colors"
    ADD CONSTRAINT "user_level_colors_pkey" PRIMARY KEY ("user_id", "level_id");



ALTER TABLE ONLY "public"."user_sentence_knowledge"
    ADD CONSTRAINT "user_sentence_knowledge_pkey" PRIMARY KEY ("user_id", "sentence_id");



ALTER TABLE ONLY "public"."user_sentence_spelling"
    ADD CONSTRAINT "user_sentence_spelling_pkey" PRIMARY KEY ("user_id", "sentence_id", "mode");



ALTER TABLE ONLY "public"."user_sentence_tokens"
    ADD CONSTRAINT "user_sentence_tokens_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_sentences"
    ADD CONSTRAINT "user_sentences_id_user_id_key" UNIQUE ("id", "user_id");



ALTER TABLE ONLY "public"."user_sentences"
    ADD CONSTRAINT "user_sentences_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_story_progress"
    ADD CONSTRAINT "user_story_progress_pkey" PRIMARY KEY ("user_id", "story_id");



ALTER TABLE ONLY "public"."user_tag_completion"
    ADD CONSTRAINT "user_tag_completion_pkey" PRIMARY KEY ("user_id", "tag_id");



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_tags"
    ADD CONSTRAINT "user_tags_id_user_id_key" UNIQUE ("id", "user_id");



ALTER TABLE ONLY "public"."user_tags"
    ADD CONSTRAINT "user_tags_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_unit_bookmarks"
    ADD CONSTRAINT "user_unit_bookmarks_pkey" PRIMARY KEY ("user_id", "tag_id");



ALTER TABLE ONLY "public"."user_word_phonetics"
    ADD CONSTRAINT "user_word_phonetics_pkey" PRIMARY KEY ("user_id", "word_id");



ALTER TABLE ONLY "public"."user_word_spelling"
    ADD CONSTRAINT "user_word_spelling_pkey" PRIMARY KEY ("user_id", "word_id", "mode");



ALTER TABLE ONLY "public"."user_words"
    ADD CONSTRAINT "user_words_id_user_id_key" UNIQUE ("id", "user_id");



ALTER TABLE ONLY "public"."user_words"
    ADD CONSTRAINT "user_words_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_email_key" UNIQUE ("email");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."word_components"
    ADD CONSTRAINT "word_components_pkey" PRIMARY KEY ("compound_definition_id", "position", "component_definition_id");



ALTER TABLE ONLY "public"."word_rule_application_chars"
    ADD CONSTRAINT "word_rule_application_chars_pkey" PRIMARY KEY ("application_id", "char_index");



ALTER TABLE ONLY "public"."word_rule_applications"
    ADD CONSTRAINT "word_rule_applications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."words"
    ADD CONSTRAINT "words_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."words"
    ADD CONSTRAINT "words_thai_key" UNIQUE ("thai");



CREATE INDEX "definition_relations_related_definition_id_idx" ON "public"."definition_relations" USING "btree" ("related_definition_id");



CREATE INDEX "feedback_created_idx" ON "public"."feedback" USING "btree" ("created_at" DESC);



CREATE UNIQUE INDEX "feedback_server_daily_idx" ON "public"."feedback" USING "btree" (((("created_at" AT TIME ZONE 'utc'::"text"))::"date"), "choice") WHERE ("source" = 'server'::"text");



CREATE INDEX "idx_definitions_word" ON "public"."definitions" USING "btree" ("word_id");



CREATE INDEX "idx_sentence_tokens_definition" ON "public"."sentence_tokens" USING "btree" ("definition_id");



CREATE INDEX "idx_udk_definition" ON "public"."user_definition_knowledge" USING "btree" ("definition_id");



CREATE INDEX "idx_user_definition_knowledge_bookmarked" ON "public"."user_definition_knowledge" USING "btree" ("user_id") WHERE ("bookmarked" = true);



CREATE INDEX "idx_user_sentence_knowledge_bookmarked" ON "public"."user_sentence_knowledge" USING "btree" ("user_id") WHERE ("bookmarked" = true);



CREATE INDEX "idx_user_tag_completion_tag_id" ON "public"."user_tag_completion" USING "btree" ("tag_id");



CREATE INDEX "idx_user_unit_bookmarks_tag_id" ON "public"."user_unit_bookmarks" USING "btree" ("tag_id");



CREATE INDEX "idx_usk_sentence" ON "public"."user_sentence_knowledge" USING "btree" ("sentence_id");



CREATE INDEX "idx_word_rule_applications_rule_id" ON "public"."word_rule_applications" USING "btree" ("rule_id");



CREATE INDEX "idx_word_rule_applications_word_id" ON "public"."word_rule_applications" USING "btree" ("word_id");



CREATE INDEX "revenuecat_events_user_idx" ON "public"."revenuecat_events" USING "btree" ("user_id", "received_at" DESC);



CREATE INDEX "tag_groups_unit_id_idx" ON "public"."tag_groups" USING "btree" ("unit_id");



CREATE INDEX "user_activity_days_user_day_idx" ON "public"."user_activity_days" USING "btree" ("user_id", "day");



CREATE INDEX "user_definitions_user_idx" ON "public"."user_definitions" USING "btree" ("user_id");



CREATE INDEX "user_sentence_tokens_sentence_idx" ON "public"."user_sentence_tokens" USING "btree" ("user_sentence_id", "position");



CREATE INDEX "user_sentence_tokens_user_idx" ON "public"."user_sentence_tokens" USING "btree" ("user_id");



CREATE INDEX "user_sentences_user_idx" ON "public"."user_sentences" USING "btree" ("user_id");



CREATE UNIQUE INDEX "user_tag_items_unique_idx" ON "public"."user_tag_items" USING "btree" ("user_id", COALESCE("user_tag_id", "tag_id"), COALESCE("definition_id", "user_definition_id", "sentence_id", "user_sentence_id"));



CREATE INDEX "user_tag_items_user_idx" ON "public"."user_tag_items" USING "btree" ("user_id");



CREATE UNIQUE INDEX "user_tags_user_name_idx" ON "public"."user_tags" USING "btree" ("user_id", "lower"(TRIM(BOTH FROM "name")));



CREATE UNIQUE INDEX "user_words_user_thai_idx" ON "public"."user_words" USING "btree" ("user_id", "thai");



CREATE INDEX "word_components_component_definition_id_idx" ON "public"."word_components" USING "btree" ("component_definition_id");



CREATE OR REPLACE TRIGGER "definitions_publish_components" AFTER INSERT OR UPDATE OF "published" ON "public"."definitions" FOR EACH ROW EXECUTE FUNCTION "public"."publish_component_meanings"();



CREATE OR REPLACE TRIGGER "feedback_notify" AFTER INSERT ON "public"."feedback" FOR EACH ROW EXECUTE FUNCTION "public"."notify_new_feedback"();



CREATE OR REPLACE TRIGGER "sentence_tokens_publish_meanings" AFTER INSERT ON "public"."sentence_tokens" FOR EACH ROW EXECUTE FUNCTION "public"."publish_sentence_meanings"();



CREATE OR REPLACE TRIGGER "sentences_publish_meanings" AFTER INSERT OR UPDATE OF "published" ON "public"."sentences" FOR EACH ROW EXECUTE FUNCTION "public"."publish_sentence_meanings"();



CREATE OR REPLACE TRIGGER "tag_definitions_set_position" BEFORE INSERT ON "public"."tag_definitions" FOR EACH ROW EXECUTE FUNCTION "public"."set_tag_definition_position"();



CREATE OR REPLACE TRIGGER "tag_sentences_set_position" BEFORE INSERT ON "public"."tag_sentences" FOR EACH ROW EXECUTE FUNCTION "public"."set_tag_sentence_position"();



CREATE OR REPLACE TRIGGER "trg_definitions_version" BEFORE UPDATE ON "public"."definitions" FOR EACH ROW EXECUTE FUNCTION "public"."increment_version"();



CREATE OR REPLACE TRIGGER "trg_prevent_is_admin_self_elevation" BEFORE UPDATE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."prevent_is_admin_self_elevation"();



CREATE OR REPLACE TRIGGER "trg_sentences_version" BEFORE UPDATE ON "public"."sentences" FOR EACH ROW EXECUTE FUNCTION "public"."increment_version"();



CREATE OR REPLACE TRIGGER "trg_udk_touch" BEFORE UPDATE ON "public"."user_definition_knowledge" FOR EACH ROW EXECUTE FUNCTION "public"."touch_updated_at"();



CREATE OR REPLACE TRIGGER "trg_user_definition_knowledge_bookmarked_at" BEFORE INSERT OR UPDATE ON "public"."user_definition_knowledge" FOR EACH ROW EXECUTE FUNCTION "public"."set_bookmarked_at"();



CREATE OR REPLACE TRIGGER "trg_user_sentence_knowledge_bookmarked_at" BEFORE INSERT OR UPDATE ON "public"."user_sentence_knowledge" FOR EACH ROW EXECUTE FUNCTION "public"."set_bookmarked_at"();



CREATE OR REPLACE TRIGGER "trg_user_tag_completion_timestamps" BEFORE INSERT OR UPDATE ON "public"."user_tag_completion" FOR EACH ROW EXECUTE FUNCTION "public"."set_user_tag_completion_timestamps"();



CREATE OR REPLACE TRIGGER "trg_usk_touch" BEFORE UPDATE ON "public"."user_sentence_knowledge" FOR EACH ROW EXECUTE FUNCTION "public"."touch_updated_at"();



CREATE OR REPLACE TRIGGER "trg_words_version" BEFORE UPDATE ON "public"."words" FOR EACH ROW EXECUTE FUNCTION "public"."increment_version"();



CREATE OR REPLACE TRIGGER "word_components_publish_components" AFTER INSERT ON "public"."word_components" FOR EACH ROW EXECUTE FUNCTION "public"."publish_component_meanings"();



ALTER TABLE ONLY "public"."ai_lookup_usage"
    ADD CONSTRAINT "ai_lookup_usage_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."definition_relations"
    ADD CONSTRAINT "definition_relations_definition_id_fkey" FOREIGN KEY ("definition_id") REFERENCES "public"."definitions"("id");



ALTER TABLE ONLY "public"."definition_relations"
    ADD CONSTRAINT "definition_relations_related_definition_id_fkey" FOREIGN KEY ("related_definition_id") REFERENCES "public"."definitions"("id");



ALTER TABLE ONLY "public"."definitions"
    ADD CONSTRAINT "definitions_word_id_fkey" FOREIGN KEY ("word_id") REFERENCES "public"."words"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."feedback"
    ADD CONSTRAINT "feedback_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."premium_testers"
    ADD CONSTRAINT "premium_testers_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."sentence_tokens"
    ADD CONSTRAINT "sentence_tokens_definition_id_fkey" FOREIGN KEY ("definition_id") REFERENCES "public"."definitions"("id");



ALTER TABLE ONLY "public"."sentence_tokens"
    ADD CONSTRAINT "sentence_tokens_sentence_id_fkey" FOREIGN KEY ("sentence_id") REFERENCES "public"."sentences"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."story_sentences"
    ADD CONSTRAINT "story_sentences_sentence_id_fkey" FOREIGN KEY ("sentence_id") REFERENCES "public"."sentences"("id");



ALTER TABLE ONLY "public"."story_sentences"
    ADD CONSTRAINT "story_sentences_speaker_id_fkey" FOREIGN KEY ("speaker_id") REFERENCES "public"."characters"("id");



ALTER TABLE ONLY "public"."story_sentences"
    ADD CONSTRAINT "story_sentences_story_id_fkey" FOREIGN KEY ("story_id") REFERENCES "public"."stories"("id");



ALTER TABLE ONLY "public"."tag_definitions"
    ADD CONSTRAINT "tag_definitions_definition_id_fkey" FOREIGN KEY ("definition_id") REFERENCES "public"."definitions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tag_definitions"
    ADD CONSTRAINT "tag_definitions_tag_id_fkey" FOREIGN KEY ("tag_id") REFERENCES "public"."tags"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tag_groups"
    ADD CONSTRAINT "tag_groups_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."tags"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tag_groups"
    ADD CONSTRAINT "tag_groups_unit_id_fkey" FOREIGN KEY ("unit_id") REFERENCES "public"."tags"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tag_sentences"
    ADD CONSTRAINT "tag_sentences_sentence_id_fkey" FOREIGN KEY ("sentence_id") REFERENCES "public"."sentences"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tag_sentences"
    ADD CONSTRAINT "tag_sentences_tag_id_fkey" FOREIGN KEY ("tag_id") REFERENCES "public"."tags"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tag_stories"
    ADD CONSTRAINT "tag_stories_story_id_fkey" FOREIGN KEY ("story_id") REFERENCES "public"."stories"("id");



ALTER TABLE ONLY "public"."tag_stories"
    ADD CONSTRAINT "tag_stories_tag_id_fkey" FOREIGN KEY ("tag_id") REFERENCES "public"."tags"("id");



ALTER TABLE ONLY "public"."user_definition_knowledge"
    ADD CONSTRAINT "udk_rating_fk" FOREIGN KEY ("rating") REFERENCES "public"."knowledge_levels"("id");



ALTER TABLE ONLY "public"."user_activity_days"
    ADD CONSTRAINT "user_activity_days_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_definition_knowledge"
    ADD CONSTRAINT "user_definition_knowledge_definition_id_fkey" FOREIGN KEY ("definition_id") REFERENCES "public"."definitions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_definition_knowledge"
    ADD CONSTRAINT "user_definition_knowledge_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_definitions"
    ADD CONSTRAINT "user_definitions_rating_fkey" FOREIGN KEY ("rating") REFERENCES "public"."knowledge_levels"("id");



ALTER TABLE ONLY "public"."user_definitions"
    ADD CONSTRAINT "user_definitions_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_definitions"
    ADD CONSTRAINT "user_definitions_user_word_id_user_id_fkey" FOREIGN KEY ("user_word_id", "user_id") REFERENCES "public"."user_words"("id", "user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_definitions"
    ADD CONSTRAINT "user_definitions_word_id_fkey" FOREIGN KEY ("word_id") REFERENCES "public"."words"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_entitlements"
    ADD CONSTRAINT "user_entitlements_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_goal_settings"
    ADD CONSTRAINT "user_goal_settings_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_item_practice"
    ADD CONSTRAINT "user_item_practice_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_level_colors"
    ADD CONSTRAINT "user_level_colors_level_id_fkey" FOREIGN KEY ("level_id") REFERENCES "public"."knowledge_levels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_level_colors"
    ADD CONSTRAINT "user_level_colors_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_knowledge"
    ADD CONSTRAINT "user_sentence_knowledge_sentence_id_fkey" FOREIGN KEY ("sentence_id") REFERENCES "public"."sentences"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_knowledge"
    ADD CONSTRAINT "user_sentence_knowledge_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_spelling"
    ADD CONSTRAINT "user_sentence_spelling_sentence_id_fkey" FOREIGN KEY ("sentence_id") REFERENCES "public"."sentences"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_spelling"
    ADD CONSTRAINT "user_sentence_spelling_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_tokens"
    ADD CONSTRAINT "user_sentence_tokens_definition_id_fkey" FOREIGN KEY ("definition_id") REFERENCES "public"."definitions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_tokens"
    ADD CONSTRAINT "user_sentence_tokens_user_definition_id_user_id_fkey" FOREIGN KEY ("user_definition_id", "user_id") REFERENCES "public"."user_definitions"("id", "user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_tokens"
    ADD CONSTRAINT "user_sentence_tokens_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_tokens"
    ADD CONSTRAINT "user_sentence_tokens_user_sentence_id_user_id_fkey" FOREIGN KEY ("user_sentence_id", "user_id") REFERENCES "public"."user_sentences"("id", "user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentences"
    ADD CONSTRAINT "user_sentences_rating_fkey" FOREIGN KEY ("rating") REFERENCES "public"."knowledge_levels"("id");



ALTER TABLE ONLY "public"."user_sentences"
    ADD CONSTRAINT "user_sentences_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_story_progress"
    ADD CONSTRAINT "user_story_progress_story_id_fkey" FOREIGN KEY ("story_id") REFERENCES "public"."stories"("id");



ALTER TABLE ONLY "public"."user_story_progress"
    ADD CONSTRAINT "user_story_progress_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."user_tag_completion"
    ADD CONSTRAINT "user_tag_completion_tag_id_fkey" FOREIGN KEY ("tag_id") REFERENCES "public"."tags"("id");



ALTER TABLE ONLY "public"."user_tag_completion"
    ADD CONSTRAINT "user_tag_completion_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_definition_id_fkey" FOREIGN KEY ("definition_id") REFERENCES "public"."definitions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_sentence_id_fkey" FOREIGN KEY ("sentence_id") REFERENCES "public"."sentences"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_tag_id_fkey" FOREIGN KEY ("tag_id") REFERENCES "public"."tags"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_user_definition_id_user_id_fkey" FOREIGN KEY ("user_definition_id", "user_id") REFERENCES "public"."user_definitions"("id", "user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_user_sentence_fk" FOREIGN KEY ("user_sentence_id", "user_id") REFERENCES "public"."user_sentences"("id", "user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tag_items"
    ADD CONSTRAINT "user_tag_items_user_tag_id_user_id_fkey" FOREIGN KEY ("user_tag_id", "user_id") REFERENCES "public"."user_tags"("id", "user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_tags"
    ADD CONSTRAINT "user_tags_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_unit_bookmarks"
    ADD CONSTRAINT "user_unit_bookmarks_tag_id_fkey" FOREIGN KEY ("tag_id") REFERENCES "public"."tags"("id");



ALTER TABLE ONLY "public"."user_unit_bookmarks"
    ADD CONSTRAINT "user_unit_bookmarks_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."user_word_phonetics"
    ADD CONSTRAINT "user_word_phonetics_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_word_phonetics"
    ADD CONSTRAINT "user_word_phonetics_word_id_fkey" FOREIGN KEY ("word_id") REFERENCES "public"."words"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_word_spelling"
    ADD CONSTRAINT "user_word_spelling_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_word_spelling"
    ADD CONSTRAINT "user_word_spelling_word_id_fkey" FOREIGN KEY ("word_id") REFERENCES "public"."words"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_words"
    ADD CONSTRAINT "user_words_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_sentence_knowledge"
    ADD CONSTRAINT "usk_rating_fk" FOREIGN KEY ("rating") REFERENCES "public"."knowledge_levels"("id");



ALTER TABLE ONLY "public"."word_components"
    ADD CONSTRAINT "word_components_component_definition_id_fkey" FOREIGN KEY ("component_definition_id") REFERENCES "public"."definitions"("id");



ALTER TABLE ONLY "public"."word_components"
    ADD CONSTRAINT "word_components_compound_definition_id_fkey" FOREIGN KEY ("compound_definition_id") REFERENCES "public"."definitions"("id");



ALTER TABLE ONLY "public"."word_rule_application_chars"
    ADD CONSTRAINT "word_rule_application_chars_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."word_rule_applications"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."word_rule_applications"
    ADD CONSTRAINT "word_rule_applications_rule_id_fkey" FOREIGN KEY ("rule_id") REFERENCES "public"."rules"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."word_rule_applications"
    ADD CONSTRAINT "word_rule_applications_word_id_fkey" FOREIGN KEY ("word_id") REFERENCES "public"."words"("id") ON DELETE CASCADE;



CREATE POLICY "Admins can update all rows" ON "public"."users" FOR UPDATE USING ("public"."is_admin"());



CREATE POLICY "Admins can view all rows" ON "public"."users" FOR SELECT USING ("public"."is_admin"());



CREATE POLICY "admins change voice choices" ON "public"."audio_voice_choices" TO "authenticated" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins read revenuecat events" ON "public"."revenuecat_events" FOR SELECT TO "authenticated" USING ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."characters" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."definition_relations" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."definitions" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."knowledge_levels" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."rules" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."sentence_tokens" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."sentences" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."stories" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."story_sentences" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."tag_definitions" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."tag_sentences" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."tag_stories" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."tags" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."word_components" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."word_rule_application_chars" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."word_rule_applications" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_can_write" ON "public"."words" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_full_access" ON "public"."user_definition_knowledge" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_full_access" ON "public"."user_level_colors" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_full_access" ON "public"."user_sentence_knowledge" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "admins_full_access" ON "public"."user_story_progress" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



ALTER TABLE "public"."ai_lookup_usage" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "ai_lookup_usage: read own" ON "public"."ai_lookup_usage" FOR SELECT TO "authenticated" USING (("user_id" = "auth"."uid"()));



ALTER TABLE "public"."app_config" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "app_config admins update" ON "public"."app_config" FOR UPDATE TO "authenticated" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "app_config readable by everyone" ON "public"."app_config" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."audio_voice_choices" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."characters" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."definition_relations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."definitions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "everyone can read voice choices" ON "public"."audio_voice_choices" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."feedback" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "feedback - admin select" ON "public"."feedback" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."users" "u"
  WHERE (("u"."id" = "auth"."uid"()) AND "u"."is_admin"))));



CREATE POLICY "feedback - admin update" ON "public"."feedback" FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM "public"."users" "u"
  WHERE (("u"."id" = "auth"."uid"()) AND "u"."is_admin"))));



CREATE POLICY "feedback - insert" ON "public"."feedback" FOR INSERT TO "authenticated", "anon" WITH CHECK (((("user_id" IS NULL) OR ("user_id" = "auth"."uid"())) AND ("source" <> 'server'::"text")));



ALTER TABLE "public"."knowledge_levels" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "own activity days - delete" ON "public"."user_activity_days" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own activity days - insert" ON "public"."user_activity_days" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own activity days - select" ON "public"."user_activity_days" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own activity days - update" ON "public"."user_activity_days" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own completion - insert" ON "public"."user_tag_completion" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own completion - select" ON "public"."user_tag_completion" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own completion - update" ON "public"."user_tag_completion" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own entitlements readable" ON "public"."user_entitlements" FOR SELECT TO "authenticated" USING ((("user_id" = "auth"."uid"()) OR "public"."is_admin"()));



CREATE POLICY "own goal settings - insert" ON "public"."user_goal_settings" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own goal settings - select" ON "public"."user_goal_settings" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own goal settings - update" ON "public"."user_goal_settings" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own item practice - delete" ON "public"."user_item_practice" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own item practice - insert" ON "public"."user_item_practice" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own item practice - select" ON "public"."user_item_practice" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own item practice - update" ON "public"."user_item_practice" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_definitions" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_sentence_tokens" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_sentences" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_tag_items" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_tags" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_word_phonetics" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - delete" ON "public"."user_words" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - insert" ON "public"."user_definitions" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - insert" ON "public"."user_sentence_tokens" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - insert" ON "public"."user_sentences" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - insert" ON "public"."user_tag_items" FOR INSERT TO "authenticated" WITH CHECK ((("auth"."uid"() = "user_id") AND (("tag_id" IS NULL) OR (EXISTS ( SELECT 1
   FROM "public"."tags" "t"
  WHERE (("t"."id" = "user_tag_items"."tag_id") AND "t"."published" AND (NOT "t"."is_group")))))));



CREATE POLICY "own rows - insert" ON "public"."user_tags" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - insert" ON "public"."user_word_phonetics" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - insert" ON "public"."user_words" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_definitions" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_sentence_tokens" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_sentences" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_tag_items" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_tags" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_word_phonetics" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - select" ON "public"."user_words" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - update" ON "public"."user_definitions" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - update" ON "public"."user_sentence_tokens" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - update" ON "public"."user_sentences" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - update" ON "public"."user_tag_items" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK ((("auth"."uid"() = "user_id") AND (("tag_id" IS NULL) OR (EXISTS ( SELECT 1
   FROM "public"."tags" "t"
  WHERE (("t"."id" = "user_tag_items"."tag_id") AND "t"."published" AND (NOT "t"."is_group")))))));



CREATE POLICY "own rows - update" ON "public"."user_tags" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - update" ON "public"."user_word_phonetics" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own rows - update" ON "public"."user_words" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own sentence spelling - delete" ON "public"."user_sentence_spelling" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own sentence spelling - insert" ON "public"."user_sentence_spelling" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own sentence spelling - select" ON "public"."user_sentence_spelling" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own sentence spelling - update" ON "public"."user_sentence_spelling" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own tag completion rows only" ON "public"."user_tag_completion" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "own unit bookmark rows only" ON "public"."user_unit_bookmarks" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "own word spelling - delete" ON "public"."user_word_spelling" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own word spelling - insert" ON "public"."user_word_spelling" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "own word spelling - select" ON "public"."user_word_spelling" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "own word spelling - update" ON "public"."user_word_spelling" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "owner_full_access" ON "public"."user_definition_knowledge" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "owner_full_access" ON "public"."user_level_colors" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "owner_full_access" ON "public"."user_sentence_knowledge" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "owner_full_access" ON "public"."user_story_progress" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."premium_testers" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "premium_testers admins write" ON "public"."premium_testers" TO "authenticated" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



CREATE POLICY "premium_testers own row" ON "public"."premium_testers" FOR SELECT TO "authenticated" USING ((("user_id" = "auth"."uid"()) OR "public"."is_admin"()));



CREATE POLICY "public_can_read" ON "public"."characters" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."definition_relations" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."definitions" FOR SELECT USING ("published");



CREATE POLICY "public_can_read" ON "public"."knowledge_levels" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."rules" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."sentence_tokens" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."sentences" FOR SELECT USING ("published");



CREATE POLICY "public_can_read" ON "public"."stories" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."story_sentences" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."tag_definitions" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."tag_sentences" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."tag_stories" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."tags" FOR SELECT USING ("published");



CREATE POLICY "public_can_read" ON "public"."word_components" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."word_rule_application_chars" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."word_rule_applications" FOR SELECT USING (true);



CREATE POLICY "public_can_read" ON "public"."words" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."definitions" "d"
  WHERE (("d"."word_id" = "words"."id") AND "d"."published"))));



ALTER TABLE "public"."revenuecat_events" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rules" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."sentence_tokens" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."sentences" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."stories" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."story_sentences" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tag_definitions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tag_groups" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "tag_groups admins delete" ON "public"."tag_groups" FOR DELETE TO "authenticated" USING ("public"."is_admin"());



CREATE POLICY "tag_groups admins insert" ON "public"."tag_groups" FOR INSERT TO "authenticated" WITH CHECK ("public"."is_admin"());



CREATE POLICY "tag_groups readable by everyone" ON "public"."tag_groups" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."tag_sentences" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tag_stories" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tags" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "udk_own" ON "public"."user_definition_knowledge" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "ulc_own" ON "public"."user_level_colors" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."user_activity_days" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_definition_knowledge" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_definitions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_entitlements" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_goal_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_item_practice" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_level_colors" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_sentence_knowledge" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_sentence_spelling" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_sentence_tokens" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_sentences" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_story_progress" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_tag_completion" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_tag_items" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_tags" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_unit_bookmarks" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_word_phonetics" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_word_spelling" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_words" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "users_read_own" ON "public"."users" FOR SELECT USING (("auth"."uid"() = "id"));



CREATE POLICY "users_update_own" ON "public"."users" FOR UPDATE USING (("auth"."uid"() = "id")) WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "usk_own" ON "public"."user_sentence_knowledge" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."word_components" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."word_rule_application_chars" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."word_rule_applications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."words" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";





GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";






















































































































































REVOKE ALL ON FUNCTION "public"."ai_lookup_refund"("p_user" "uuid", "p_kind" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."ai_lookup_refund"("p_user" "uuid", "p_kind" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."ai_lookup_take"("p_user" "uuid", "p_limit" integer, "p_kind" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."ai_lookup_take"("p_user" "uuid", "p_limit" integer, "p_kind" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."delete_tag"("p_tag_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."delete_tag"("p_tag_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."delete_tag"("p_tag_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_tag"("p_tag_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_user_email_update"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_user_email_update"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_user_email_update"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."has_premium"("p_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."has_premium"("p_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."has_premium"("p_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."increment_version"() TO "anon";
GRANT ALL ON FUNCTION "public"."increment_version"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."increment_version"() TO "service_role";



GRANT ALL ON FUNCTION "public"."is_admin"() TO "anon";
GRANT ALL ON FUNCTION "public"."is_admin"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_admin"() TO "service_role";



GRANT ALL ON FUNCTION "public"."merge_user_word"("p_user_word_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."merge_user_word"("p_user_word_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."merge_user_word"("p_user_word_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."notify_new_feedback"() TO "anon";
GRANT ALL ON FUNCTION "public"."notify_new_feedback"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."notify_new_feedback"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."popular_user_sentences"("p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."popular_user_sentences"("p_limit" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."popular_user_sentences"("p_limit" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."popular_user_words"("p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."popular_user_words"("p_limit" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."popular_user_words"("p_limit" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."prevent_is_admin_self_elevation"() TO "anon";
GRANT ALL ON FUNCTION "public"."prevent_is_admin_self_elevation"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."prevent_is_admin_self_elevation"() TO "service_role";



GRANT ALL ON FUNCTION "public"."publish_component_meanings"() TO "anon";
GRANT ALL ON FUNCTION "public"."publish_component_meanings"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."publish_component_meanings"() TO "service_role";



GRANT ALL ON FUNCTION "public"."publish_sentence_meanings"() TO "anon";
GRANT ALL ON FUNCTION "public"."publish_sentence_meanings"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."publish_sentence_meanings"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."publish_unit"("p_tag_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."publish_unit"("p_tag_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."publish_unit"("p_tag_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."record_item_practice"("p_items" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_item_practice"("p_items" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."record_item_practice"("p_items" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."record_item_practice"("p_items" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."record_spelling_time"("p_item_type" "text", "p_item_id" "uuid", "p_mode" "text", "p_time_ms" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_spelling_time"("p_item_type" "text", "p_item_id" "uuid", "p_mode" "text", "p_time_ms" integer) TO "anon";
GRANT ALL ON FUNCTION "public"."record_spelling_time"("p_item_type" "text", "p_item_id" "uuid", "p_mode" "text", "p_time_ms" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."record_spelling_time"("p_item_type" "text", "p_item_id" "uuid", "p_mode" "text", "p_time_ms" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."set_bookmarked_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_bookmarked_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_bookmarked_at"() TO "service_role";



GRANT ALL ON FUNCTION "public"."set_tag_definition_position"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_tag_definition_position"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_tag_definition_position"() TO "service_role";



GRANT ALL ON FUNCTION "public"."set_tag_sentence_position"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_tag_sentence_position"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_tag_sentence_position"() TO "service_role";



GRANT ALL ON FUNCTION "public"."set_user_tag_completion_timestamps"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_user_tag_completion_timestamps"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_user_tag_completion_timestamps"() TO "service_role";



GRANT ALL ON FUNCTION "public"."touch_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."touch_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."touch_updated_at"() TO "service_role";


















GRANT ALL ON TABLE "public"."ai_lookup_usage" TO "anon";
GRANT ALL ON TABLE "public"."ai_lookup_usage" TO "authenticated";
GRANT ALL ON TABLE "public"."ai_lookup_usage" TO "service_role";



GRANT ALL ON TABLE "public"."app_config" TO "anon";
GRANT ALL ON TABLE "public"."app_config" TO "authenticated";
GRANT ALL ON TABLE "public"."app_config" TO "service_role";



GRANT ALL ON TABLE "public"."audio_voice_choices" TO "anon";
GRANT ALL ON TABLE "public"."audio_voice_choices" TO "authenticated";
GRANT ALL ON TABLE "public"."audio_voice_choices" TO "service_role";



GRANT ALL ON TABLE "public"."characters" TO "anon";
GRANT ALL ON TABLE "public"."characters" TO "authenticated";
GRANT ALL ON TABLE "public"."characters" TO "service_role";



GRANT ALL ON TABLE "public"."definition_relations" TO "anon";
GRANT ALL ON TABLE "public"."definition_relations" TO "authenticated";
GRANT ALL ON TABLE "public"."definition_relations" TO "service_role";



GRANT ALL ON TABLE "public"."definitions" TO "anon";
GRANT ALL ON TABLE "public"."definitions" TO "authenticated";
GRANT ALL ON TABLE "public"."definitions" TO "service_role";



GRANT ALL ON TABLE "public"."feedback" TO "anon";
GRANT ALL ON TABLE "public"."feedback" TO "authenticated";
GRANT ALL ON TABLE "public"."feedback" TO "service_role";



GRANT ALL ON TABLE "public"."knowledge_levels" TO "anon";
GRANT ALL ON TABLE "public"."knowledge_levels" TO "authenticated";
GRANT ALL ON TABLE "public"."knowledge_levels" TO "service_role";



GRANT ALL ON TABLE "public"."premium_testers" TO "anon";
GRANT ALL ON TABLE "public"."premium_testers" TO "authenticated";
GRANT ALL ON TABLE "public"."premium_testers" TO "service_role";



GRANT ALL ON TABLE "public"."revenuecat_events" TO "anon";
GRANT ALL ON TABLE "public"."revenuecat_events" TO "authenticated";
GRANT ALL ON TABLE "public"."revenuecat_events" TO "service_role";



GRANT ALL ON TABLE "public"."rules" TO "anon";
GRANT ALL ON TABLE "public"."rules" TO "authenticated";
GRANT ALL ON TABLE "public"."rules" TO "service_role";



GRANT ALL ON TABLE "public"."sentence_tokens" TO "anon";
GRANT ALL ON TABLE "public"."sentence_tokens" TO "authenticated";
GRANT ALL ON TABLE "public"."sentence_tokens" TO "service_role";



GRANT ALL ON TABLE "public"."sentences" TO "anon";
GRANT ALL ON TABLE "public"."sentences" TO "authenticated";
GRANT ALL ON TABLE "public"."sentences" TO "service_role";



GRANT ALL ON TABLE "public"."stories" TO "anon";
GRANT ALL ON TABLE "public"."stories" TO "authenticated";
GRANT ALL ON TABLE "public"."stories" TO "service_role";



GRANT ALL ON TABLE "public"."story_sentences" TO "anon";
GRANT ALL ON TABLE "public"."story_sentences" TO "authenticated";
GRANT ALL ON TABLE "public"."story_sentences" TO "service_role";



GRANT ALL ON TABLE "public"."tag_definitions" TO "anon";
GRANT ALL ON TABLE "public"."tag_definitions" TO "authenticated";
GRANT ALL ON TABLE "public"."tag_definitions" TO "service_role";



GRANT ALL ON TABLE "public"."tag_groups" TO "anon";
GRANT ALL ON TABLE "public"."tag_groups" TO "authenticated";
GRANT ALL ON TABLE "public"."tag_groups" TO "service_role";



GRANT ALL ON TABLE "public"."tag_sentences" TO "anon";
GRANT ALL ON TABLE "public"."tag_sentences" TO "authenticated";
GRANT ALL ON TABLE "public"."tag_sentences" TO "service_role";



GRANT ALL ON TABLE "public"."tag_stories" TO "anon";
GRANT ALL ON TABLE "public"."tag_stories" TO "authenticated";
GRANT ALL ON TABLE "public"."tag_stories" TO "service_role";



GRANT ALL ON TABLE "public"."tags" TO "anon";
GRANT ALL ON TABLE "public"."tags" TO "authenticated";
GRANT ALL ON TABLE "public"."tags" TO "service_role";



GRANT ALL ON TABLE "public"."user_activity_days" TO "anon";
GRANT ALL ON TABLE "public"."user_activity_days" TO "authenticated";
GRANT ALL ON TABLE "public"."user_activity_days" TO "service_role";



GRANT ALL ON TABLE "public"."user_definition_knowledge" TO "anon";
GRANT ALL ON TABLE "public"."user_definition_knowledge" TO "authenticated";
GRANT ALL ON TABLE "public"."user_definition_knowledge" TO "service_role";



GRANT ALL ON TABLE "public"."user_definitions" TO "anon";
GRANT ALL ON TABLE "public"."user_definitions" TO "authenticated";
GRANT ALL ON TABLE "public"."user_definitions" TO "service_role";



GRANT ALL ON TABLE "public"."user_entitlements" TO "anon";
GRANT ALL ON TABLE "public"."user_entitlements" TO "authenticated";
GRANT ALL ON TABLE "public"."user_entitlements" TO "service_role";



GRANT ALL ON TABLE "public"."user_goal_settings" TO "anon";
GRANT ALL ON TABLE "public"."user_goal_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."user_goal_settings" TO "service_role";



GRANT ALL ON TABLE "public"."user_item_practice" TO "anon";
GRANT ALL ON TABLE "public"."user_item_practice" TO "authenticated";
GRANT ALL ON TABLE "public"."user_item_practice" TO "service_role";



GRANT ALL ON TABLE "public"."user_level_colors" TO "anon";
GRANT ALL ON TABLE "public"."user_level_colors" TO "authenticated";
GRANT ALL ON TABLE "public"."user_level_colors" TO "service_role";



GRANT ALL ON TABLE "public"."user_sentence_knowledge" TO "anon";
GRANT ALL ON TABLE "public"."user_sentence_knowledge" TO "authenticated";
GRANT ALL ON TABLE "public"."user_sentence_knowledge" TO "service_role";



GRANT ALL ON TABLE "public"."user_sentence_spelling" TO "anon";
GRANT ALL ON TABLE "public"."user_sentence_spelling" TO "authenticated";
GRANT ALL ON TABLE "public"."user_sentence_spelling" TO "service_role";



GRANT ALL ON TABLE "public"."user_sentence_tokens" TO "anon";
GRANT ALL ON TABLE "public"."user_sentence_tokens" TO "authenticated";
GRANT ALL ON TABLE "public"."user_sentence_tokens" TO "service_role";



GRANT ALL ON TABLE "public"."user_sentences" TO "anon";
GRANT ALL ON TABLE "public"."user_sentences" TO "authenticated";
GRANT ALL ON TABLE "public"."user_sentences" TO "service_role";



GRANT ALL ON TABLE "public"."user_story_progress" TO "anon";
GRANT ALL ON TABLE "public"."user_story_progress" TO "authenticated";
GRANT ALL ON TABLE "public"."user_story_progress" TO "service_role";



GRANT ALL ON TABLE "public"."user_tag_completion" TO "anon";
GRANT ALL ON TABLE "public"."user_tag_completion" TO "authenticated";
GRANT ALL ON TABLE "public"."user_tag_completion" TO "service_role";



GRANT ALL ON TABLE "public"."user_tag_items" TO "anon";
GRANT ALL ON TABLE "public"."user_tag_items" TO "authenticated";
GRANT ALL ON TABLE "public"."user_tag_items" TO "service_role";



GRANT ALL ON TABLE "public"."user_tags" TO "anon";
GRANT ALL ON TABLE "public"."user_tags" TO "authenticated";
GRANT ALL ON TABLE "public"."user_tags" TO "service_role";



GRANT ALL ON TABLE "public"."user_unit_bookmarks" TO "anon";
GRANT ALL ON TABLE "public"."user_unit_bookmarks" TO "authenticated";
GRANT ALL ON TABLE "public"."user_unit_bookmarks" TO "service_role";



GRANT ALL ON TABLE "public"."user_word_phonetics" TO "anon";
GRANT ALL ON TABLE "public"."user_word_phonetics" TO "authenticated";
GRANT ALL ON TABLE "public"."user_word_phonetics" TO "service_role";



GRANT ALL ON TABLE "public"."user_word_spelling" TO "anon";
GRANT ALL ON TABLE "public"."user_word_spelling" TO "authenticated";
GRANT ALL ON TABLE "public"."user_word_spelling" TO "service_role";



GRANT ALL ON TABLE "public"."user_words" TO "anon";
GRANT ALL ON TABLE "public"."user_words" TO "authenticated";
GRANT ALL ON TABLE "public"."user_words" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."users" TO "anon";
GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."users" TO "authenticated";
GRANT ALL ON TABLE "public"."users" TO "service_role";



GRANT UPDATE("display_name") ON TABLE "public"."users" TO "authenticated";



GRANT UPDATE("multi_sense_strategy") ON TABLE "public"."users" TO "authenticated";



GRANT ALL ON TABLE "public"."word_components" TO "anon";
GRANT ALL ON TABLE "public"."word_components" TO "authenticated";
GRANT ALL ON TABLE "public"."word_components" TO "service_role";



GRANT ALL ON TABLE "public"."word_rule_application_chars" TO "anon";
GRANT ALL ON TABLE "public"."word_rule_application_chars" TO "authenticated";
GRANT ALL ON TABLE "public"."word_rule_application_chars" TO "service_role";



GRANT ALL ON TABLE "public"."word_rule_applications" TO "anon";
GRANT ALL ON TABLE "public"."word_rule_applications" TO "authenticated";
GRANT ALL ON TABLE "public"."word_rule_applications" TO "service_role";



GRANT ALL ON TABLE "public"."words" TO "anon";
GRANT ALL ON TABLE "public"."words" TO "authenticated";
GRANT ALL ON TABLE "public"."words" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";































