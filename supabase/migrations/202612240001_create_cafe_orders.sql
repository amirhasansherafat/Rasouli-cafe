-- Rasouli Cafe ordering foundation
-- Apply this file in Supabase SQL Editor for project jrcfbqgyavnkytefkxnf.
create extension if not exists pgcrypto;

create table if not exists public.cafe_orders (
  id uuid primary key default gen_random_uuid(),
  customer_name text not null check (char_length(customer_name) between 2 and 120),
  customer_phone text not null check (char_length(customer_phone) between 7 and 24),
  fulfillment text not null check (fulfillment in ('pickup','courier')),
  delivery_address text,
  payment_method text not null check (payment_method in ('cash','online')),
  notes text,
  subtotal numeric(12,2) not null default 0 check (subtotal >= 0),
  status text not null default 'new' check (status in ('new','confirmed','preparing','ready','out_for_delivery','completed','cancelled')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint courier_requires_address check (fulfillment <> 'courier' or nullif(trim(delivery_address),'') is not null)
);

create table if not exists public.cafe_order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.cafe_orders(id) on delete cascade,
  product_id uuid,
  product_name text not null,
  quantity integer not null check (quantity between 1 and 30),
  unit_price numeric(12,2) not null check (unit_price >= 0),
  line_total numeric(12,2) generated always as (quantity * unit_price) stored
);
create index if not exists cafe_orders_created_at_idx on public.cafe_orders(created_at desc);
create index if not exists cafe_orders_status_idx on public.cafe_orders(status);
create index if not exists cafe_order_items_order_id_idx on public.cafe_order_items(order_id);

alter table public.cafe_orders enable row level security;
alter table public.cafe_order_items enable row level security;

drop policy if exists "Admins can read cafe orders" on public.cafe_orders;
create policy "Admins can read cafe orders" on public.cafe_orders for select to authenticated
using (exists (select 1 from public.admin_users a where a.user_id = auth.uid()));
drop policy if exists "Admins can update cafe orders" on public.cafe_orders;
create policy "Admins can update cafe orders" on public.cafe_orders for update to authenticated
using (exists (select 1 from public.admin_users a where a.user_id = auth.uid()))
with check (exists (select 1 from public.admin_users a where a.user_id = auth.uid()));
drop policy if exists "Admins can read cafe order items" on public.cafe_order_items;
create policy "Admins can read cafe order items" on public.cafe_order_items for select to authenticated
using (exists (select 1 from public.admin_users a where a.user_id = auth.uid()));
revoke all on public.cafe_orders from anon, authenticated;
revoke all on public.cafe_order_items from anon, authenticated;
grant select, update on public.cafe_orders to authenticated;
grant select on public.cafe_order_items to authenticated;

create or replace function public.place_cafe_order(
  p_customer_name text,
  p_customer_phone text,
  p_fulfillment text,
  p_delivery_address text,
  p_payment_method text,
  p_notes text,
  p_items jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_order_id uuid;
  v_subtotal numeric(12,2) := 0;
  v_item record;
  v_product public.menu_items%rowtype;
  v_qty integer;
begin
  if nullif(trim(p_customer_name),'') is null or char_length(trim(p_customer_name)) > 120 then
    raise exception 'نام مشتری معتبر نیست';
  end if;
  if nullif(trim(p_customer_phone),'') is null or char_length(trim(p_customer_phone)) > 24 then
    raise exception 'شماره تماس معتبر نیست';
  end if;
  if p_fulfillment not in ('pickup','courier') then raise exception 'روش دریافت معتبر نیست'; end if;
  if p_fulfillment = 'courier' and nullif(trim(p_delivery_address),'') is null then raise exception 'برای ارسال، آدرس لازم است'; end if;
  if p_fulfillment = 'courier' and char_length(trim(p_delivery_address)) > 500 then raise exception 'آدرس بیش از حد طولانی است'; end if;
  if p_payment_method not in ('cash','online') then raise exception 'روش پرداخت معتبر نیست'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 40 then
    raise exception 'سبد خرید معتبر نیست';
  end if;

  insert into public.cafe_orders(customer_name,customer_phone,fulfillment,delivery_address,payment_method,notes)
  values(trim(p_customer_name),trim(p_customer_phone),p_fulfillment,nullif(trim(p_delivery_address),''),p_payment_method,left(coalesce(p_notes,''),1000))
  returning id into v_order_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    begin
      v_qty := (v_item.value->>'quantity')::integer;
    exception when others then raise exception 'تعداد محصول معتبر نیست'; end;
    if v_qty < 1 or v_qty > 30 then raise exception 'تعداد محصول باید بین ۱ تا ۳۰ باشد'; end if;
    select * into v_product from public.menu_items
      where id = (v_item.value->>'product_id')::uuid and is_available = true;
    if not found or v_product.price is null then raise exception 'یکی از محصولات دیگر موجود نیست'; end if;
    insert into public.cafe_order_items(order_id,product_id,product_name,quantity,unit_price)
    values(v_order_id,v_product.id,v_product.name,v_qty,v_product.price);
    v_subtotal := v_subtotal + (v_product.price * v_qty);
  end loop;

  update public.cafe_orders set subtotal=v_subtotal where id=v_order_id;
  return jsonb_build_object('order_id',v_order_id,'subtotal',v_subtotal,'status','new');
exception when others then
  if v_order_id is not null then delete from public.cafe_orders where id=v_order_id; end if;
  raise;
end;
$$;
revoke all on function public.place_cafe_order(text,text,text,text,text,text,jsonb) from public;
grant execute on function public.place_cafe_order(text,text,text,text,text,text,jsonb) to anon, authenticated;

-- Optional convenience trigger for updated_at
create or replace function public.set_cafe_order_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end; $$;
drop trigger if exists cafe_orders_updated_at on public.cafe_orders;
create trigger cafe_orders_updated_at before update on public.cafe_orders
for each row execute function public.set_cafe_order_updated_at();
