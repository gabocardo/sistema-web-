begin;
-- Consulta leve para o quadro de pedidos: só itens da cozinha e os convites citados neles.
create or replace function public.board_list() returns jsonb language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if not exists(select 1 from public.team_members where user_id=auth.uid()) then raise exception 'Acesso não autorizado'; end if;
 return jsonb_build_object(
  'items',(select coalesce(jsonb_agg(i order by i.created_at,i.id),'[]') from public.items i where i.sector='cozinha'),
  'tickets',(select coalesce(jsonb_agg(jsonb_build_object('id',t.id,'code',t.code,'participant_name',t.participant_name,'closed',t.closed)),'[]')
             from public.tickets t where t.id in (select ticket_id from public.items where sector='cozinha')));
end $$;
revoke all on function public.board_list() from public;
grant execute on function public.board_list() to authenticated;
commit;
