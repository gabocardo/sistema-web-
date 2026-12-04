begin;
create or replace function public.reception_action(p_ticket uuid,p_action text,p_value text default '') returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare r text;t public.tickets;stamp timestamptz;
begin
select role into r from public.team_members where user_id=auth.uid();
if r is null then raise exception 'Acesso não autorizado'; end if;
select * into t from public.tickets where id=p_ticket for update;
if not found then raise exception 'Convite não encontrado'; end if;
if t.available then raise exception 'Registre a venda do convite primeiro'; end if; if p_action='entry' then
 if r not in ('admin','entrada','caixa') then raise exception 'Sem permissão para entrada'; end if;
 if not t.paid then raise exception 'Pagamento pendente'; end if;
 select entered_at into stamp from public.checkins where ticket_id=t.id;
 if found then return jsonb_build_object('message','Entrada já registrada','at',stamp); end if;
 insert into public.checkins(ticket_id,actor) values(t.id,auth.uid());
elsif p_action='benefit' then
 if not t.paid then raise exception 'Pagamento pendente'; end if;
 if p_value is null or p_value not in ('initial_card','final_card','drink') then raise exception 'Benefício inválido'; end if;
 if r<>'admin' and not (p_value='drink' and r in ('cozinha','entrada','caixa','alimentos','cartelas')) and not (p_value in ('initial_card','final_card') and r in ('entrada','caixa','cartelas','alimentos')) then raise exception 'Sem permissão para esta entrega'; end if;
 select claimed_at into stamp from public.benefit_claims where ticket_id=t.id and benefit=p_value;
 if found then return jsonb_build_object('message','Benefício já retirado','at',stamp); end if;
 insert into public.benefit_claims(ticket_id,benefit,actor) values(t.id,p_value,auth.uid());
elsif p_action='payment' then
 if r not in ('admin','entrada','caixa') then raise exception 'Sem permissão para receber'; end if;
 if t.paid then return jsonb_build_object('message','Convite já pago'); end if;
 if p_value is null or p_value not in ('Pix','Dinheiro','Cartão') then raise exception 'Forma de pagamento inválida'; end if;
 update public.tickets set paid=true,payment_method=p_value where id=t.id;
elsif p_action='name' then
 if r not in ('admin','entrada','caixa') then raise exception 'Sem permissão para editar'; end if;
 update public.tickets set participant_name=nullif(trim(p_value),'') where id=t.id;
else raise exception 'Operação desconhecida'; end if;
insert into public.audit_log(actor,action,ticket_id,details) values(auth.uid(),p_action,t.id,jsonb_build_object('before',to_jsonb(t),'value',p_value));
return jsonb_build_object('message','Operação registrada');
end $$;

create or replace function public.claim_welcome_kit(p_ticket uuid) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare t public.tickets;
begin
 if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa','cartelas','alimentos')) then raise exception 'Sem permissão para entrega'; end if;
 select * into t from public.tickets where id=p_ticket for update;
 if not found or t.available or not t.paid then raise exception 'Convite não vendido ou pagamento pendente'; end if;
 insert into public.benefit_claims(ticket_id,benefit,actor) select t.id,b,auth.uid() from unnest(array['initial_card','final_card','welcome_kit']) b on conflict do nothing;
 insert into public.audit_log(actor,action,ticket_id) values(auth.uid(),'welcome_kit',t.id);
 return jsonb_build_object('message','Kit registrado como entregue');
end $$;
revoke all on function public.claim_welcome_kit(uuid) from public;
grant execute on function public.claim_welcome_kit(uuid) to authenticated;


commit;