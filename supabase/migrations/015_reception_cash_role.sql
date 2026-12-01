begin;
create or replace function public.sell_numbered(p_request uuid,p_ticket uuid,p_type text,p_name text,p_method text,p_phone text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare t public.tickets;e public.events;r public.sale_requests;payload jsonb;sale_result jsonb;
begin
if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa')) then raise exception 'Sem permissão para vender';end if;
if p_type is null or p_type not in ('antecipado','porta') or p_method is null or p_method not in ('Pix','Dinheiro','Cartão') then raise exception 'Venda inválida';end if;

if length(coalesce(p_phone,''))>30 or length(coalesce(p_name,''))>150 then raise exception 'Dados muito longos';end if;
payload:=jsonb_build_object('ticket',p_ticket,'type',p_type,'name',p_name,'method',p_method,'phone',p_phone);
insert into public.sale_requests(id,actor,payload)values(p_request,auth.uid(),payload)on conflict do nothing;
select * into strict r from public.sale_requests where id=p_request for update;
if r.actor<>auth.uid() or r.payload<>payload then raise exception 'Identificador já utilizado';end if;
if r.result is not null then return r.result;end if;
select * into t from public.tickets where id=p_ticket for update;
if not found or not t.available then raise exception 'Convite já vendido ou indisponível. Atualize a lista.';end if;
select * into strict e from public.events where id=t.event_id for share;
update public.tickets set available=false,participant_name=nullif(trim(p_name),''),contact=nullif(trim(p_phone),''),
 sale_type=p_type,price=case when p_type='porta' then e.door_price else e.ticket_price end,
 paid=p_method<>'Pendente',payment_method=nullif(p_method,'Pendente'),sold_by=auth.uid(),sold_at=now()
where id=t.id returning * into t;
insert into public.audit_log(actor,action,ticket_id,details)values(auth.uid(),'sale',t.id,to_jsonb(t));
sale_result:=jsonb_build_array(to_jsonb(t)-'contact');
update public.sale_requests set result=sale_result where id=p_request;
return sale_result;
end $$;

create or replace function public.ticket_phones() returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
begin
if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa')) then raise exception 'Sem permissão';end if;
return (select coalesce(jsonb_object_agg(id,contact),'{}') from public.tickets where contact is not null);
end $$;
revoke all on function public.ticket_phones() from public;
grant execute on function public.ticket_phones() to authenticated;

create or replace function public.ticket_phone(p_ticket uuid,p_phone text default null)
returns text language plpgsql security definer set search_path=public,pg_temp as $$
declare value text;
begin
if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa')) then raise exception 'Sem permissão';end if;
if p_phone is not null then
if length(p_phone)>30 then raise exception 'Telefone muito longo';end if;
update public.tickets set contact=nullif(trim(p_phone),'') where id=p_ticket;
insert into public.audit_log(actor,action,ticket_id)values(auth.uid(),'phone',p_ticket);
end if;
select contact into value from public.tickets where id=p_ticket;
return value;
end $$;
revoke all on function public.ticket_phone(uuid,text) from public;
grant execute on function public.ticket_phone(uuid,text) to authenticated;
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
 if r<>'admin' and not (p_value='drink' and r in ('cozinha','entrada','caixa')) and not (p_value in ('initial_card','final_card') and r in ('entrada','caixa','cartelas')) then raise exception 'Sem permissão para esta entrega'; end if;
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
 if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa','cartelas')) then raise exception 'Sem permissão para entrega'; end if;
 select * into t from public.tickets where id=p_ticket for update;
 if not found or t.available or not t.paid then raise exception 'Convite não vendido ou pagamento pendente'; end if;
 insert into public.benefit_claims(ticket_id,benefit,actor) select t.id,b,auth.uid() from unnest(array['initial_card','final_card','welcome_kit']) b on conflict do nothing;
 insert into public.audit_log(actor,action,ticket_id) values(auth.uid(),'welcome_kit',t.id);
 return jsonb_build_object('message','Kit registrado como entregue');
end $$;
revoke all on function public.claim_welcome_kit(uuid) from public;
grant execute on function public.claim_welcome_kit(uuid) to authenticated;

create or replace function public.settle_items(p_request uuid,p_ticket uuid,p_items uuid[],p_method text,p_close boolean,p_expected numeric) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare t public.tickets;req public.sale_requests;payload jsonb;outcome jsonb;amount_due numeric;ids uuid[];
begin
 if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa')) then raise exception 'Sem permissão para receber';end if;
 if p_request is null or p_close is null or p_method is null or p_method not in ('Pix','Dinheiro','Cartão') then raise exception 'Pagamento inválido';end if;
 payload:=jsonb_build_object('action','settle_items','ticket',p_ticket,'items',p_items,'method',p_method,'close',p_close,'expected',p_expected);
 insert into public.sale_requests(id,actor,payload)values(p_request,auth.uid(),payload)on conflict do nothing;
 select * into strict req from public.sale_requests where id=p_request for update;
 if req.actor<>auth.uid() or req.payload<>payload then raise exception 'Identificador já utilizado';end if;
 if req.result is not null then return req.result;end if;
 select * into t from public.tickets where id=p_ticket for update;
 if not found or t.available or t.closed then raise exception 'Comanda indisponível ou encerrada';end if;
 if p_close then
  select coalesce(array_agg(id),'{}'::uuid[]) into ids from public.items where ticket_id=t.id and status<>'cancelado' and paid_amount<price*quantity;
 else
  ids:=p_items;
  if coalesce(cardinality(ids),0)=0 or cardinality(ids)<>(select count(distinct x) from unnest(ids)x) then raise exception 'Selecione itens válidos';end if;
  if cardinality(ids)<>(select count(*) from public.items where id=any(ids) and ticket_id=t.id and status<>'cancelado' and paid_amount<price*quantity) then raise exception 'Item já pago ou indisponível. Atualize a comanda.';end if;
 end if;
 select coalesce(sum(price*quantity-paid_amount),0) into amount_due from public.items where id=any(ids);
 if p_expected is distinct from amount_due then raise exception 'Saldo alterado. Atualize a comanda antes de receber.';end if;
 if amount_due>0 then insert into public.payments(ticket_id,amount,method,actor)values(t.id,amount_due,p_method,auth.uid());end if;
 update public.items set paid_amount=price*quantity where id=any(ids);
 if p_close then update public.tickets set closed=true where id=t.id;end if;
 insert into public.audit_log(actor,action,ticket_id,details)values(auth.uid(),'settle_items',t.id,payload||jsonb_build_object('settled_items',ids,'amount',amount_due));
 outcome:=jsonb_build_object('message',case when p_close then 'Comanda encerrada' else 'Itens pagos. Comanda continua aberta.' end,'amount',amount_due);
 update public.sale_requests set result=outcome where id=p_request;
 return outcome;
end $$;
revoke all on function public.settle_items(uuid,uuid,uuid[],text,boolean,numeric) from public;
grant execute on function public.settle_items(uuid,uuid,uuid[],text,boolean,numeric) to authenticated;


commit;
