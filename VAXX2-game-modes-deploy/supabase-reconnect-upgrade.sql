-- VAXX 2 Wi-Fi resilience + match recovery upgrade
-- Run this ONCE in Supabase Dashboard -> SQL Editor on the existing VAXX 2 project.
-- It is designed to upgrade the original vaxx2-supabase-setup.sql schema in place.
-- Existing room codes and saved game_state values are preserved.

-- Ensure heartbeat/session columns exist (safe for older installations).
alter table public.vaxx2_rooms
  add column if not exists last_seen_host timestamptz not null default now(),
  add column if not exists last_seen_guest timestamptz,
  add column if not exists expires_at timestamptz not null default (now() + interval '24 hours');

-- Keep any currently active test rooms available for another 24 hours after this upgrade.
update public.vaxx2_rooms
set expires_at = greatest(expires_at, now() + interval '24 hours')
where expires_at > now();

-- New rooms now remain joinable for 24 hours after their last successful heartbeat.
create or replace function public.vaxx2_create_room(p_code text, p_player_id uuid, p_secret uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if p_code is null or p_code !~ '^[0-9]{6}$' or p_player_id is null or p_secret is null then
    return jsonb_build_object('ok', false, 'message', 'Código o jugador inválido.');
  end if;
  delete from public.vaxx2_rooms where expires_at < now();
  insert into public.vaxx2_rooms(code, host_id, host_secret, expires_at, last_seen_host)
  values (p_code, p_player_id, p_secret, now() + interval '24 hours', now());
  return jsonb_build_object('ok', true, 'code', p_code);
end;
$$;

-- A new guest can take over an abandoned guest seat after 90 seconds.
-- The old game_state is deliberately preserved, so the new guest resumes the same match.
create or replace function public.vaxx2_join_room(p_code text, p_player_id uuid, p_secret uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.vaxx2_rooms%rowtype;
begin
  if p_code is null or p_code !~ '^[0-9]{6}$' or p_player_id is null or p_secret is null then
    return jsonb_build_object('ok', false, 'message', 'Código inválido.');
  end if;
  select * into r from public.vaxx2_rooms where code = p_code and expires_at > now() for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if r.host_id = p_player_id then
    return jsonb_build_object('ok', false, 'message', 'El anfitrión no puede unirse como rival.');
  end if;
  if r.guest_id is not null and r.guest_id <> p_player_id
     and r.last_seen_guest > now() - interval '90 seconds' then
    return jsonb_build_object('ok', false, 'message', 'Esta sala tiene otro jugador conectado.');
  end if;
  update public.vaxx2_rooms
    set guest_id = p_player_id, guest_secret = p_secret, last_seen_guest = now(),
        intent = null, handled_intent_id = intent_id,
        expires_at = now() + interval '24 hours', updated_at = now()
    where code = p_code;
  return jsonb_build_object('ok', true, 'host_id', r.host_id, 'guest_id', p_player_id);
end;
$$;

-- Polling is also the heartbeat. The active caller is reported online immediately.
-- A returning player with the same saved room secret reclaims their seat without creating a new room.
create or replace function public.vaxx2_poll_room(p_code text, p_player_id uuid, p_secret uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.vaxx2_rooms%rowtype; is_host boolean;
begin
  select * into r from public.vaxx2_rooms where code = p_code and expires_at > now() for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  is_host := (r.host_id = p_player_id and r.host_secret = p_secret);
  if not is_host and (r.guest_id is null or r.guest_id <> p_player_id or r.guest_secret is distinct from p_secret) then
    return jsonb_build_object('ok', false, 'error', 'not_member');
  end if;
  if is_host then
    update public.vaxx2_rooms
      set last_seen_host = now(), expires_at = now() + interval '24 hours'
      where code = p_code;
  else
    update public.vaxx2_rooms
      set last_seen_guest = now(), expires_at = now() + interval '24 hours'
      where code = p_code;
  end if;
  return jsonb_build_object(
    'ok', true,
    'host_id', r.host_id,
    'guest_id', r.guest_id,
    'state', r.game_state,
    'alt', r.alt,
    'intent_id', r.intent_id,
    'handled_intent_id', r.handled_intent_id,
    'intent', r.intent,
    'host_online', case when is_host then true else (r.last_seen_host > now() - interval '20 seconds') end,
    'guest_online', case when is_host then (r.last_seen_guest > now() - interval '20 seconds') else true end
  );
end;
$$;

create or replace function public.vaxx2_push_state(
  p_code text, p_player_id uuid, p_secret uuid, p_state jsonb, p_alt boolean, p_handled_intent_id bigint
)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if p_state is null or jsonb_typeof(p_state) <> 'object' or pg_column_size(p_state) > 20000 then
    return jsonb_build_object('ok', false, 'message', 'Estado de partida inválido.');
  end if;
  update public.vaxx2_rooms
    set game_state = p_state, alt = coalesce(p_alt, false),
        handled_intent_id = greatest(handled_intent_id, coalesce(p_handled_intent_id, 0)),
        updated_at = now(), expires_at = now() + interval '24 hours', last_seen_host = now()
    where code = p_code and host_id = p_player_id and host_secret = p_secret
      and guest_id is not null and expires_at > now();
  if not found then
    return jsonb_build_object('ok', false, 'message', 'No autorizado para actualizar esta partida.');
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.vaxx2_send_intent(
  p_code text, p_player_id uuid, p_secret uuid, p_action text, p_value jsonb default null
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.vaxx2_rooms%rowtype;
begin
  if p_action is null or p_action not in ('roll','wild','piece','cell','extract','cancel') then
    return jsonb_build_object('ok', false, 'message', 'Movimiento no permitido.');
  end if;
  select * into r from public.vaxx2_rooms
    where code = p_code and guest_id = p_player_id and guest_secret = p_secret and expires_at > now() for update;
  if not found then
    return jsonb_build_object('ok', false, 'message', 'No eres el segundo jugador de esta sala.');
  end if;
  if r.intent_id > r.handled_intent_id then
    return jsonb_build_object('ok', false, 'message', 'Tu movimiento anterior todavía se está procesando.');
  end if;
  update public.vaxx2_rooms
    set intent_id = intent_id + 1,
        intent = jsonb_build_object('action', p_action, 'value', p_value),
        last_seen_guest = now(), updated_at = now(), expires_at = now() + interval '24 hours'
    where code = p_code;
  return jsonb_build_object('ok', true);
end;
$$;

-- Only an explicit "Salir de sala" action calls this function.
create or replace function public.vaxx2_leave_room(p_code text, p_player_id uuid, p_secret uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  update public.vaxx2_rooms set expires_at = now(), updated_at = now()
    where code = p_code and host_id = p_player_id and host_secret = p_secret;
  if found then return jsonb_build_object('ok', true); end if;
  update public.vaxx2_rooms
    set guest_id = null, guest_secret = null, last_seen_guest = null, intent = null,
        handled_intent_id = intent_id, updated_at = now()
    where code = p_code and guest_id = p_player_id and guest_secret = p_secret;
  return jsonb_build_object('ok', true);
end;
$$;

-- Keep RPCs private from PUBLIC and explicitly available to the browser roles.
revoke all on function public.vaxx2_create_room(text, uuid, uuid) from public;
revoke all on function public.vaxx2_join_room(text, uuid, uuid) from public;
revoke all on function public.vaxx2_poll_room(text, uuid, uuid) from public;
revoke all on function public.vaxx2_push_state(text, uuid, uuid, jsonb, boolean, bigint) from public;
revoke all on function public.vaxx2_send_intent(text, uuid, uuid, text, jsonb) from public;
revoke all on function public.vaxx2_leave_room(text, uuid, uuid) from public;
grant execute on function public.vaxx2_create_room(text, uuid, uuid) to anon, authenticated;
grant execute on function public.vaxx2_join_room(text, uuid, uuid) to anon, authenticated;
grant execute on function public.vaxx2_poll_room(text, uuid, uuid) to anon, authenticated;
grant execute on function public.vaxx2_push_state(text, uuid, uuid, jsonb, boolean, bigint) to anon, authenticated;
grant execute on function public.vaxx2_send_intent(text, uuid, uuid, text, jsonb) to anon, authenticated;
grant execute on function public.vaxx2_leave_room(text, uuid, uuid) to anon, authenticated;

-- Supabase readiness check.
create or replace function public.vaxx2_ping()
returns jsonb language sql security definer set search_path = '' as $$
  select jsonb_build_object('ok', true, 'app', 'VAXX 2', 'status', 'ready');
$$;
revoke all on function public.vaxx2_ping() from public;
grant execute on function public.vaxx2_ping() to anon, authenticated;

-- Done. Existing game states are kept. A room now expires 24 hours after its last heartbeat.
