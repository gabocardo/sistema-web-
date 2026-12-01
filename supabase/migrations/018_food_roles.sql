begin; alter table public.team_members drop constraint team_members_role_check; alter table public.team_members add constraint team_members_role_check check(role in ('admin','entrada','caixa','cozinha','alimentos','cartelas'));
create or replace function public.submit_cart(p_request uuid, p_ticket uuid, p_lines jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  payload_input jsonb := jsonb_build_object('action','cart','ticket',p_ticket,'lines',p_lines);
  previous public.sale_requests;
  product public.products;
  line jsonb;
  quantity integer;
  result_data jsonb;
  total numeric := 0;
begin
  if not exists(select 1 from public.team_members where user_id=auth.uid() and role in ('admin','entrada','caixa','alimentos','cartelas')) then
    raise exception 'Sem permissão para lançar pedidos';
  end if;
  if jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'Pedido inválido'; end if;
  if jsonb_array_length(p_lines) not between 1 and 100 then raise exception 'Selecione de 1 a 100 produtos'; end if;
  if (select count(distinct item->>'product_id') from jsonb_array_elements(p_lines) item) <> jsonb_array_length(p_lines) then
    raise exception 'Produto repetido ou inválido';
  end if;
  insert into public.sale_requests(id,actor,payload) values(p_request,auth.uid(),payload_input) on conflict do nothing;
  select * into strict previous from public.sale_requests where id=p_request for update;
  if previous.actor<>auth.uid() or previous.payload<>payload_input then raise exception 'Pedido divergente'; end if;
  if previous.result is not null then return previous.result; end if;
  perform 1 from public.tickets where id=p_ticket and not closed for update;
  if not found then raise exception 'Comanda indisponível ou encerrada'; end if;
  for line in select value from jsonb_array_elements(p_lines) order by value->>'product_id' loop
    select * into product from public.products where id=(line->>'product_id')::uuid and active for share;
    if not found or product.price is distinct from (line->>'price')::numeric then
      raise exception 'O catálogo mudou. Atualize o pedido para conferir os preços.';
    end if;
    quantity := (line->>'quantity')::integer;
    if quantity is null or quantity not between 1 and 100 then raise exception 'Quantidade inválida'; end if;
    if product.sector='cozinha' and line->>'table_number' is not null and (line->>'table_number') !~ '^[1-9][0-9]{0,3}$' then raise exception 'Número de mesa inválido'; end if;
    perform set_config('bingo.table_number',case when product.sector='cozinha' then coalesce(line->>'table_number','') else '' end,true);
    perform set_config('bingo.order_id',p_request::text,true);
    perform public.service_action(gen_random_uuid(),'order',jsonb_build_object('ticket_id',p_ticket,'product_id',product.id,'quantity',quantity));
    total := total + product.price * quantity;
  end loop;
  result_data := jsonb_build_object('total',total,'pedido',p_request);
  update public.sale_requests set result=result_data where id=p_request;
  return result_data;
end $$;


create or replace function public.service_action(p_request uuid,p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare r text; t public.tickets;p public.products;i public.items;req public.sale_requests;input jsonb;outcome jsonb;due numeric;received numeric;value numeric;target text;
begin
select role into r from public.team_members where user_id=auth.uid();
if r is null then raise exception 'Acesso não autorizado'; end if;
input:=jsonb_build_object('action',p_action,'data',p_data);
insert into public.sale_requests(id,actor,payload) values(p_request,auth.uid(),input) on conflict do nothing;
select * into req from public.sale_requests where id=p_request for update;
if req.actor<>auth.uid() or req.payload<>input then raise exception 'Identificador já utilizado'; end if;
if req.result is not null then return req.result; end if;
if p_action='product' then
 if r<>'admin' then raise exception 'Apenas administração'; end if;
 if nullif(trim(p_data->>'name'),'') is null then raise exception 'Informe o nome'; end if;
 insert into public.products(id,name,sector,price,round,active,requires_preparation) values(coalesce(nullif(p_data->>'id','')::uuid,gen_random_uuid()),trim(p_data->>'name'),p_data->>'sector',(p_data->>'price')::numeric,nullif(p_data->>'round',''),coalesce((p_data->>'active')::boolean,true),coalesce((p_data->>'requires_preparation')::boolean,p_data->>'sector'='cozinha')) on conflict(id) do update set name=excluded.name,price=excluded.price,sector=excluded.sector,round=excluded.round,active=excluded.active;
else
 select * into t from public.tickets where id=(p_data->>'ticket_id')::uuid for update;
 if not found then raise exception 'Convite não encontrado'; end if;
 if t.available then raise exception 'Registre a venda do convite primeiro'; end if; if p_action='order' then
  if t.closed then raise exception 'Comanda encerrada'; end if;
  select * into p from public.products where id=(p_data->>'product_id')::uuid and active for share;
  if not found then raise exception 'Produto indisponível'; end if;
  if r not in ('admin','entrada','caixa') and not (r='alimentos' and p.sector='cozinha') and not (r='cartelas' and p.sector='cartelas') then raise exception 'Sem permissão para este setor'; end if;
  insert into public.items(ticket_id,product_id,name,sector,round,quantity,price,actor) values(t.id,p.id,p.name,p.sector,p.round,(p_data->>'quantity')::integer,p.price,auth.uid());
 elsif p_action='status' then
  select * into i from public.items where id=(p_data->>'item_id')::uuid and ticket_id=t.id for update;
  if not found then raise exception 'Pedido não encontrado'; end if;
  if r<>'admin' and r<>i.sector and not (r='alimentos' and i.sector='cozinha') then raise exception 'Sem permissão para este setor'; end if;
  target:=p_data->>'status';
  if target='cancelado' then
   if nullif(trim(p_data->>'reason'),'') is null then raise exception 'Informe o motivo'; end if;
   if t.closed or i.paid_amount>0 then raise exception 'Comanda com pagamento: ajuste financeiro necessário'; end if;
   if i.status='cancelado' or (i.status='entregue' and r<>'admin') then raise exception 'Cancelamento não permitido'; end if;
  elsif not ((i.status='recebido' and target in ('em preparo','pronto','entregue')) or (i.status='em preparo' and target in ('pronto','entregue')) or (i.status='pronto' and target='entregue')) then raise exception 'Mudança de situação inválida'; end if;
  update public.items set status=target,reason=case when target='cancelado' then p_data->>'reason' else null end where id=i.id;
 elsif p_action='pay' then
  raise exception 'Atualize o site e utilize o pagamento por itens';
 elsif p_action='reopen' then
  if r<>'admin' then raise exception 'Apenas administração'; end if;
  if nullif(trim(p_data->>'reason'),'') is null then raise exception 'Informe o motivo'; end if;
  update public.tickets set closed=false where id=t.id;
 else raise exception 'Operação desconhecida'; end if;
end if;
insert into public.audit_log(actor,action,ticket_id,details) values(auth.uid(),p_action,t.id,jsonb_build_object('input',p_data,'item_before',to_jsonb(i),'ticket_before',to_jsonb(t)));
outcome:=jsonb_build_object('message','Operação registrada');
update public.sale_requests set result=outcome where id=p_request;
return outcome;
end $$;
commit;
