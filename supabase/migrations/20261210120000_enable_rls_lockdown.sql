-- =====================================================================
-- Security lockdown (Supabase advisor: rls_disabled_in_public, sensitive_columns_exposed)
--
-- Before this migration 18 public tables had RLS disabled, so anyone holding the public
-- anon key (it ships in the JS bundle) could read and modify children, homes (incl. wifi
-- passwords), contacts, documents, invites, profiles, etc.
--
-- This migration:
--   1. Adds SECURITY DEFINER helper functions so policies never query their own table
--      (that is what caused "infinite recursion detected in policy" errors).
--   2. Replaces recursive / over-permissive policies.
--   3. Adds policies for tables that had none (invites, home_access, bag_*).
--   4. Adds get_invite_preview(token) for the logged-out invite page and
--      accept_invite_v2(invite_id) which performs the whole invite acceptance server-side.
--   5. Enables RLS on every public table.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Helper functions (SECURITY DEFINER, fixed search_path)
-- ---------------------------------------------------------------------

-- Harden existing helpers: pin search_path so they can't be hijacked.
alter function public.has_child_access(uuid, uuid) set search_path = public;
alter function public.is_guardian(uuid, uuid) set search_path = public;
alter function public.can_manage_helpers(uuid, uuid) set search_path = public;
alter function public.is_home_admin(uuid, uuid) set search_path = public;
alter function public.can_see_home(uuid, uuid) set search_path = public;
alter function public.can_access_child_space(uuid, uuid, text) set search_path = public;
alter function public.get_child_id_from_child_space(uuid) set search_path = public;
alter function public.has_child_capability(uuid, uuid, text) set search_path = public;

create or replace function public.has_child_space_access(p_child_space_id uuid, p_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from child_space_access where child_space_id = p_child_space_id and user_id = p_user_id);
$$;

create or replace function public.is_family_member(p_family_id uuid, p_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from family_members where family_id = p_family_id and user_id = p_user_id);
$$;

create or replace function public.family_has_members(p_family_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from family_members where family_id = p_family_id);
$$;

create or replace function public.child_has_guardians(p_child_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from child_guardians where child_id = p_child_id);
$$;

create or replace function public.has_access_to_home_child(p_home_id uuid, p_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  -- true when the user has access to any child that has a space in this home
  select exists (
    select 1 from child_spaces cs
    join child_access ca on ca.child_id = cs.child_id
    where cs.home_id = p_home_id and ca.user_id = p_user_id
  );
$$;

create or replace function public.home_created_by(p_home_id uuid, p_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from homes where id = p_home_id and created_by = p_user_id);
$$;

-- Can p_viewer see p_target's profile? (shares a child, a home, a family, or an invite)
create or replace function public.can_see_profile(p_target uuid, p_viewer uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select p_viewer is not null and (
    p_target = p_viewer
    or exists (select 1 from child_access a join child_access b on a.child_id = b.child_id
               where a.user_id = p_viewer and b.user_id = p_target)
    or exists (select 1 from home_memberships a join home_memberships b on a.home_id = b.home_id
               where a.user_id = p_viewer and b.user_id = p_target)
    or exists (select 1 from family_members a join family_members b on a.family_id = b.family_id
               where a.user_id = p_viewer and b.user_id = p_target)
    or exists (select 1 from invites i
               where (i.invited_by = p_viewer and i.accepted_by = p_target)
                  or (i.invited_by = p_target and i.accepted_by = p_viewer))
  );
$$;

-- Is the user a guardian of the invite's child (or any of its selected children)?
create or replace function public.is_guardian_for_invite(p_child_id uuid, p_selected uuid[], p_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from child_access
    where user_id = p_user_id and role_type = 'guardian'
      and (child_id = p_child_id or child_id = any (coalesce(p_selected, '{}')))
  );
$$;

revoke all on function
  public.has_child_space_access(uuid, uuid), public.is_family_member(uuid, uuid),
  public.family_has_members(uuid), public.child_has_guardians(uuid),
  public.has_access_to_home_child(uuid, uuid), public.home_created_by(uuid, uuid),
  public.can_see_profile(uuid, uuid), public.is_guardian_for_invite(uuid, uuid[], uuid)
from public, anon;
grant execute on function
  public.has_child_space_access(uuid, uuid), public.is_family_member(uuid, uuid),
  public.family_has_members(uuid), public.child_has_guardians(uuid),
  public.has_access_to_home_child(uuid, uuid), public.home_created_by(uuid, uuid),
  public.can_see_profile(uuid, uuid), public.is_guardian_for_invite(uuid, uuid[], uuid)
to authenticated;

-- ---------------------------------------------------------------------
-- 2. Replace recursive / over-permissive policies
-- ---------------------------------------------------------------------

-- child_access: self-referencing ALL policy -> infinite recursion. Specific policies remain.
drop policy if exists "Guardians can manage child_access" on public.child_access;

-- child_guardians: ALL policy bypassed the "keep at least one guardian" rule; insert check was a tautology.
drop policy if exists "Guardians can manage child_guardians" on public.child_guardians;
drop policy if exists child_guardians_insert on public.child_guardians;
create policy child_guardians_insert on public.child_guardians for insert to authenticated
  with check (
    can_manage_helpers(child_id, auth.uid())
    or (user_id = auth.uid() and is_guardian(child_id, auth.uid()))
    or (user_id = auth.uid() and not child_has_guardians(child_id)
        and exists (select 1 from children c where c.id = child_id and c.created_by = auth.uid()))
  );

-- child_spaces <-> child_space_access policies referenced each other -> recursion.
drop policy if exists "Users can view child spaces based on access type" on public.child_spaces;
drop policy if exists child_spaces_select on public.child_spaces;
create policy child_spaces_select on public.child_spaces for select to authenticated
  using (has_child_access(child_id, auth.uid()) or has_child_space_access(id, auth.uid()));
drop policy if exists child_spaces_insert on public.child_spaces;
create policy child_spaces_insert on public.child_spaces for insert to authenticated
  with check (
    is_guardian(child_id, auth.uid())
    or (has_child_access(child_id, auth.uid()) and is_home_admin(home_id, auth.uid()))
  );

drop policy if exists "Guardians can manage child_space_access" on public.child_space_access;
drop policy if exists child_space_access_select on public.child_space_access;
drop policy if exists child_space_access_select_guardian on public.child_space_access;
create policy child_space_access_select_guardian on public.child_space_access for select to authenticated
  using (is_guardian(get_child_id_from_child_space(child_space_id), auth.uid()));
-- Was: any user could grant themselves access to any child space.
drop policy if exists child_space_access_insert on public.child_space_access;
create policy child_space_access_insert on public.child_space_access for insert to authenticated
  with check (
    can_manage_helpers(get_child_id_from_child_space(child_space_id), auth.uid())
    or (user_id = auth.uid() and has_child_access(get_child_id_from_child_space(child_space_id), auth.uid()))
  );
drop policy if exists child_space_access_update on public.child_space_access;
create policy child_space_access_update on public.child_space_access for update to authenticated
  using (
    can_manage_helpers(get_child_id_from_child_space(child_space_id), auth.uid())
    or (user_id = auth.uid() and has_child_access(get_child_id_from_child_space(child_space_id), auth.uid()))
  );

-- home_memberships: was "any user can make themselves admin of any home".
drop policy if exists home_memberships_insert on public.home_memberships;
create policy home_memberships_insert on public.home_memberships for insert to authenticated
  with check (
    is_home_admin(home_id, auth.uid())
    or is_guardian_of_home(home_id, auth.uid())
    or (user_id = auth.uid() and home_created_by(home_id, auth.uid()))
    or (user_id = auth.uid() and is_home_admin = false and has_access_to_home_child(home_id, auth.uid()))
  );
drop policy if exists "Guardians can manage home_memberships" on public.home_memberships;
create policy "Guardians can manage home_memberships" on public.home_memberships for all to authenticated
  using (is_guardian_of_home(home_id, auth.uid()))
  with check (is_guardian_of_home(home_id, auth.uid()));
drop policy if exists home_memberships_select_home on public.home_memberships;
create policy home_memberships_select_home on public.home_memberships for select to authenticated
  using (can_see_home(home_id, auth.uid()));
-- Upserts by the member themselves (onConflict) need an UPDATE path on their own row,
-- but they must not be able to promote themselves to admin.
drop policy if exists home_memberships_update_self on public.home_memberships;
create policy home_memberships_update_self on public.home_memberships for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and (is_home_admin = false or is_home_admin(home_id, auth.uid()) or home_created_by(home_id, auth.uid())));

-- family_members: recursive select + "everyone can read" + "anyone can join any family".
drop policy if exists "Users can view family members of their family" on public.family_members;
drop policy if exists "Authenticated users can view family_members" on public.family_members;
drop policy if exists "Users can join family via valid invite" on public.family_members;
drop policy if exists "Users can join families" on public.family_members;
drop policy if exists "Users can insert own membership" on public.family_members;
create policy family_members_select on public.family_members for select to authenticated
  using (user_id = auth.uid() or is_family_member(family_id, auth.uid()));
create policy family_members_insert on public.family_members for insert to authenticated
  with check (
    (user_id = auth.uid() and not family_has_members(family_id))
    or is_family_member(family_id, auth.uid())
  );

-- families: drop the "with check (true)" duplicate (other insert policy requires login).
drop policy if exists "Users can create families" on public.families;

-- profiles: "Public profiles are viewable by everyone" exposed every profile (emails, names) to anon.
drop policy if exists "Public profiles are viewable by everyone." on public.profiles;
drop policy if exists "Family members can view other family members profiles" on public.profiles;
drop policy if exists "Users can view family member profiles" on public.profiles;
drop policy if exists profiles_select_related on public.profiles;
create policy profiles_select_related on public.profiles for select to authenticated
  using (can_see_profile(id, auth.uid()));

-- ---------------------------------------------------------------------
-- 3. Policies for tables that had none
-- ---------------------------------------------------------------------

-- invites
drop policy if exists invites_select on public.invites;
create policy invites_select on public.invites for select to authenticated
  using (
    invited_by = auth.uid() or accepted_by = auth.uid()
    or is_guardian_for_invite(child_id, selected_child_ids, auth.uid())
  );
drop policy if exists invites_insert on public.invites;
create policy invites_insert on public.invites for insert to authenticated
  with check (invited_by = auth.uid());
drop policy if exists invites_update on public.invites;
create policy invites_update on public.invites for update to authenticated
  using (
    invited_by = auth.uid() or accepted_by = auth.uid()
    or is_guardian_for_invite(child_id, selected_child_ids, auth.uid())
  );
drop policy if exists invites_delete on public.invites;
create policy invites_delete on public.invites for delete to authenticated
  using (invited_by = auth.uid() or is_guardian_for_invite(child_id, selected_child_ids, auth.uid()));

-- home_access (legacy V1 caregiver list)
drop policy if exists home_access_select on public.home_access;
create policy home_access_select on public.home_access for select to authenticated
  using (caregiver_id = auth.uid() or can_see_home(home_id, auth.uid()));
drop policy if exists home_access_write on public.home_access;
create policy home_access_write on public.home_access for all to authenticated
  using (is_home_admin(home_id, auth.uid()) or is_guardian_of_home(home_id, auth.uid()) or home_created_by(home_id, auth.uid()))
  with check (is_home_admin(home_id, auth.uid()) or is_guardian_of_home(home_id, auth.uid()) or home_created_by(home_id, auth.uid()));

-- bag_essentials / bag_transfers / bag_transfer_items: everyone with access to the child
drop policy if exists bag_essentials_access on public.bag_essentials;
create policy bag_essentials_access on public.bag_essentials for all to authenticated
  using (has_child_access(child_id, auth.uid()))
  with check (has_child_access(child_id, auth.uid()));
drop policy if exists bag_transfers_access on public.bag_transfers;
create policy bag_transfers_access on public.bag_transfers for all to authenticated
  using (has_child_access(child_id, auth.uid()))
  with check (has_child_access(child_id, auth.uid()));
drop policy if exists bag_transfer_items_access on public.bag_transfer_items;
create policy bag_transfer_items_access on public.bag_transfer_items for all to authenticated
  using (exists (select 1 from bag_transfers bt where bt.id = bag_transfer_id and has_child_access(bt.child_id, auth.uid())))
  with check (exists (select 1 from bag_transfers bt where bt.id = bag_transfer_id and has_child_access(bt.child_id, auth.uid())));

-- ---------------------------------------------------------------------
-- 4. Invite RPCs
-- ---------------------------------------------------------------------

-- Logged-out invite landing page: returns only what the page displays, and only for a pending invite.
create or replace function public.get_invite_preview(p_token text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', i.id,
    'token', i.token,
    'status', i.status,
    'invitee_name', i.invitee_name,
    'invitee_label', i.invitee_label,
    'invitee_role', i.invitee_role,
    'invitee_roles', i.invitee_roles,
    'invite_type', i.invite_type,
    'child_id', i.child_id,
    'home_id', i.home_id,
    'has_own_home', i.has_own_home,
    'selected_child_ids', i.selected_child_ids,
    'selected_pet_ids', i.selected_pet_ids,
    'expires_at', i.expires_at,
    'child', (select jsonb_build_object('id', c.id, 'name', c.name, 'avatar_url', c.avatar_url) from children c where c.id = i.child_id),
    'home', (select jsonb_build_object('id', h.id, 'name', h.name) from homes h where h.id = i.home_id),
    'home_has_pets', exists (select 1 from pet_spaces ps where ps.home_id = i.home_id),
    'children', coalesce((
      select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'avatar_url', c.avatar_url))
      from children c
      where c.id = any (case when i.selected_child_ids is not null then i.selected_child_ids
                             when i.child_id is not null then array[i.child_id] else '{}'::uuid[] end)
    ), '[]'::jsonb),
    'pets', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'avatar_url', p.avatar_url))
      from pets p where p.id = any (coalesce(i.selected_pet_ids, '{}'))
    ), '[]'::jsonb)
  )
  from invites i
  where i.token = p_token and i.status = 'pending' and p_token is not null and length(p_token) > 0
  limit 1;
$$;
revoke all on function public.get_invite_preview(text) from public;
grant execute on function public.get_invite_preview(text) to anon, authenticated;

-- Old RPC trusted a caller-supplied user id. Only allow accepting for yourself.
create or replace function public.accept_invite(p_invite_id uuid, p_user_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_user_id is distinct from auth.uid() then
    return jsonb_build_object('success', false, 'error', 'Not allowed');
  end if;
  return accept_invite_v2(p_invite_id);
end;
$$;

-- Full invite acceptance for the logged-in user (replaces the client-side writes).
create or replace function public.accept_invite_v2(p_invite_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_user uuid := auth.uid();
  v_inv invites%rowtype;
  v_is_guardian boolean;
  v_helper_type text;
  v_child_ids uuid[];
  v_child uuid;
  v_pet uuid;
  v_cs record;
begin
  if v_user is null then
    return jsonb_build_object('success', false, 'error', 'Not signed in');
  end if;

  select * into v_inv from invites where id = p_invite_id for update;
  if not found or v_inv.status <> 'pending' or (v_inv.accepted_by is not null and v_inv.accepted_by <> v_user) then
    return jsonb_build_object('success', false, 'error', 'Invite not found or already accepted');
  end if;
  if v_inv.expires_at is not null and v_inv.expires_at < now() then
    return jsonb_build_object('success', false, 'error', 'Invite expired');
  end if;

  v_is_guardian := v_inv.invite_type = 'guardian'
    or (v_inv.invite_type is null and v_inv.invitee_role in ('parent', 'step_parent'));
  if not v_is_guardian then
    v_helper_type := case v_inv.invitee_role
      when 'nanny' then 'nanny' when 'babysitter' then 'nanny'
      when 'family_member' then 'family_member'
      else 'friend' end;
  end if;

  v_child_ids := case
    when coalesce(array_length(v_inv.selected_child_ids, 1), 0) > 0 then v_inv.selected_child_ids
    when v_inv.child_id is not null then array[v_inv.child_id]
    else '{}'::uuid[] end;

  foreach v_child in array v_child_ids loop
    if v_is_guardian then
      insert into child_guardians (child_id, user_id, guardian_role)
      values (v_child, v_user, v_inv.invitee_role)
      on conflict (child_id, user_id) do nothing;
    end if;

    insert into child_access (child_id, user_id, role_type, helper_type, access_level)
    values (v_child, v_user,
            case when v_is_guardian then 'guardian' else 'helper' end,
            v_helper_type,
            case when v_is_guardian then 'manage' else 'view' end)
    on conflict (child_id, user_id) do update set
      role_type = excluded.role_type, helper_type = excluded.helper_type, access_level = excluded.access_level;

    if v_is_guardian then
      insert into child_permission_overrides (child_id, user_id,
        can_view_calendar, can_edit_calendar, can_view_items, can_edit_items,
        can_upload_photos, can_add_notes, can_view_contacts, can_manage_helpers)
      values (v_child, v_user, true, true, true, true, true, true, true, true)
      on conflict (child_id, user_id) do update set
        can_view_calendar = true, can_edit_calendar = true, can_view_items = true, can_edit_items = true,
        can_upload_photos = true, can_add_notes = true, can_view_contacts = true, can_manage_helpers = true;
    end if;
  end loop;

  if v_is_guardian then
    foreach v_pet in array coalesce(v_inv.selected_pet_ids, '{}'::uuid[]) loop
      insert into pet_access (pet_id, user_id, role_type) values (v_pet, v_user, 'owner')
      on conflict (pet_id, user_id) do nothing;
    end loop;

    -- Guardians join every home of these children as admin, with access to each child space.
    for v_cs in select id, home_id from child_spaces where child_id = any (v_child_ids) loop
      insert into home_memberships (home_id, user_id, is_home_admin) values (v_cs.home_id, v_user, true)
      on conflict (home_id, user_id) do update set is_home_admin = true;
      insert into child_space_access (child_space_id, user_id, can_view_address) values (v_cs.id, v_user, true)
      on conflict (child_space_id, user_id) do nothing;
    end loop;
  elsif v_inv.home_id is not null then
    -- Helpers join only the invited home.
    insert into home_memberships (home_id, user_id, is_home_admin) values (v_inv.home_id, v_user, false)
    on conflict (home_id, user_id) do nothing;
    for v_cs in select id from child_spaces where home_id = v_inv.home_id and child_id = any (v_child_ids) loop
      insert into child_space_access (child_space_id, user_id, can_view_address) values (v_cs.id, v_user, true)
      on conflict (child_space_id, user_id) do nothing;
    end loop;
  end if;

  -- Invites that still need the invitee to set up their own home stay pending until setup-home finishes
  -- (accepted_by lets the invitee read and complete it).
  update invites set
    accepted_by = v_user,
    accepted_at = case when coalesce(v_inv.has_own_home, false) then accepted_at else now() end,
    status = case when coalesce(v_inv.has_own_home, false) then status else 'accepted' end
  where id = v_inv.id;

  return jsonb_build_object('success', true, 'child_id', v_inv.child_id, 'is_guardian', v_is_guardian);
end;
$$;
revoke all on function public.accept_invite(uuid, uuid), public.accept_invite_v2(uuid) from public, anon;
grant execute on function public.accept_invite(uuid, uuid), public.accept_invite_v2(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 5. Enable RLS everywhere in public
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  for t in select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;
