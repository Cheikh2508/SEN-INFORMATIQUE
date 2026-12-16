-- =====================================================================
-- SEN INFORMATIQUE - Schéma complet de la base de données (Supabase)
-- À exécuter UNE SEULE FOIS, sur un projet Supabase neuf :
--   Supabase > SQL Editor > New query > coller ce fichier > Run
-- Fuseau horaire : Africa/Dakar (UTC+0, pas d'heure d'été)
-- Montants en FCFA : entiers, sans décimales.
-- =====================================================================

create extension if not exists pg_trgm with schema extensions;

-- ---------------------------------------------------------------------
-- 1. TYPES (listes de valeurs autorisées)
-- ---------------------------------------------------------------------
create type public.user_role      as enum ('admin', 'vendeur');
create type public.movement_type  as enum ('entree', 'sortie', 'ajustement');
create type public.sale_status    as enum ('payee', 'partielle', 'credit', 'annulee');
create type public.payment_method as enum ('especes', 'wave', 'orange_money', 'virement');
create type public.quote_status   as enum ('brouillon', 'envoye', 'converti', 'expire', 'refuse');
create type public.po_status      as enum ('brouillon', 'commande', 'recu', 'annule');
create type public.repair_status  as enum ('recu', 'diagnostic', 'reparation', 'pret', 'livre');

-- ---------------------------------------------------------------------
-- 2. UTILISATEURS ET RÉGLAGES
-- ---------------------------------------------------------------------
create table public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text not null,
  role        public.user_role not null default 'vendeur',
  phone       text,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- Fonctions de contrôle des droits (utilisées par toutes les règles RLS)
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and active);
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles
                 where id = auth.uid() and active and role = 'admin');
$$;

create or replace function public.set_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

create trigger trg_profiles_updated before update on public.profiles
  for each row execute function public.set_updated_at();

-- À chaque création de compte (Auth), on crée le profil.
-- Le tout premier compte devient automatiquement ADMIN.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, full_name, role)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), new.email),
    case when exists (select 1 from public.profiles) then 'vendeur'::public.user_role
         else 'admin'::public.user_role end
  );
  return new;
end $$;

create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Informations de la boutique (une seule ligne)
create table public.shop_settings (
  id                      integer primary key default 1 check (id = 1),
  name                    text not null default 'SEN INFORMATIQUE',
  logo_url                text,
  address                 text not null default 'Centre commercial, Mbour, Sénégal',
  phone                   text,
  whatsapp                text,
  email                   text,
  ninea                   text,
  opening_hours           text default 'Lundi - Samedi : 9h00 - 19h00',
  about                   text,
  maps_embed_url          text,
  invoice_footer          text default 'Merci de votre confiance.',
  warranty_text           text default 'Garantie constructeur selon la durée indiquée. Non valable en cas de choc, d''oxydation ou de mauvaise utilisation. Conservez cette facture.',
  default_warranty_months integer not null default 6,
  updated_at              timestamptz not null default now()
);
insert into public.shop_settings (id) values (1);
create trigger trg_settings_updated before update on public.shop_settings
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- 3. PRODUITS ET STOCK
-- ---------------------------------------------------------------------
create table public.categories (
  id          serial primary key,
  name        text not null unique,
  slug        text not null unique,
  sort_order  integer not null default 0
);
insert into public.categories (name, slug, sort_order) values
  ('PC portable',        'pc-portable',     1),
  ('PC bureau',          'pc-bureau',       2),
  ('Écran',              'ecran',           3),
  ('Imprimante',         'imprimante',      4),
  ('Clavier / Souris',   'clavier-souris',  5),
  ('Disque dur / SSD',   'disque-ssd',      6),
  ('RAM',                'ram',             7),
  ('Accessoires',        'accessoires',     8),
  ('Réseau',             'reseau',          9),
  ('Logiciels',          'logiciels',      10);

create table public.suppliers (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  phone       text,
  email       text,
  address     text,
  notes       text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create trigger trg_suppliers_updated before update on public.suppliers
  for each row execute function public.set_updated_at();

create table public.products (
  id                  uuid primary key default gen_random_uuid(),
  name                text not null,
  category_id         integer references public.categories(id),
  brand               text,
  model               text,
  serial_number       text,
  description         text,
  purchase_price      numeric(14,0) not null default 0 check (purchase_price >= 0),
  sale_price          numeric(14,0) not null default 0 check (sale_price >= 0),
  quantity            integer not null default 0 check (quantity >= 0),
  low_stock_threshold integer not null default 3 check (low_stock_threshold >= 0),
  photo_url           text,
  supplier_id         uuid references public.suppliers(id) on delete set null,
  warranty_months     integer not null default 6 check (warranty_months >= 0),
  is_public           boolean not null default true,   -- visible sur la vitrine
  is_active           boolean not null default true,   -- "supprimé" = désactivé (garde l'historique)
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);
create index idx_products_category on public.products(category_id);
create index idx_products_brand    on public.products(brand);
create index idx_products_supplier on public.products(supplier_id);
create index idx_products_name_trgm on public.products using gin (name extensions.gin_trgm_ops);
create trigger trg_products_updated before update on public.products
  for each row execute function public.set_updated_at();

create table public.stock_movements (
  id             uuid primary key default gen_random_uuid(),
  product_id     uuid not null references public.products(id),
  movement_type  public.movement_type not null,
  delta          integer not null check (delta <> 0),  -- + entrée / - sortie
  stock_after    integer not null default 0,           -- rempli automatiquement
  reason         text,
  ref_type       text,                                  -- 'sale', 'purchase', 'cancel'...
  ref_id         uuid,
  created_by     uuid default auth.uid() references public.profiles(id),
  created_at     timestamptz not null default now()
);
create index idx_movements_product on public.stock_movements(product_id, created_at desc);

-- Chaque mouvement met à jour la quantité du produit (et refuse un stock négatif)
create or replace function public.apply_stock_movement() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_qty integer;
begin
  select quantity into v_qty from public.products where id = new.product_id for update;
  if not found then raise exception 'Produit introuvable'; end if;
  new.stock_after := v_qty + new.delta;
  if new.stock_after < 0 then
    raise exception 'Stock insuffisant (disponible : %)', v_qty;
  end if;
  perform set_config('app.stock_ok', '1', true);
  update public.products set quantity = new.stock_after where id = new.product_id;
  perform set_config('app.stock_ok', '', true);
  return new;
end $$;
create trigger trg_apply_movement before insert on public.stock_movements
  for each row execute function public.apply_stock_movement();

-- Interdit de modifier la quantité "à la main" : il faut passer par un mouvement
create or replace function public.guard_product_quantity() returns trigger
language plpgsql as $$
begin
  if new.quantity is distinct from old.quantity
     and coalesce(current_setting('app.stock_ok', true), '') <> '1' then
    raise exception 'Utilisez un ajustement de stock pour modifier la quantité';
  end if;
  return new;
end $$;
create trigger trg_guard_quantity before update on public.products
  for each row execute function public.guard_product_quantity();

-- Produit créé avec une quantité > 0 : on enregistre un mouvement "Stock initial"
create or replace function public.initial_stock_movement() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.quantity > 0 then
    perform set_config('app.stock_ok', '1', true);
    update public.products set quantity = 0 where id = new.id;
    perform set_config('app.stock_ok', '', true);
    insert into public.stock_movements (product_id, movement_type, delta, reason, ref_type)
    values (new.id, 'entree', new.quantity, 'Stock initial', 'initial');
  end if;
  return new;
end $$;
create trigger trg_initial_stock after insert on public.products
  for each row execute function public.initial_stock_movement();

-- ---------------------------------------------------------------------
-- 4. NUMÉROTATION AUTOMATIQUE (FAC-2026-0001, repart à 0001 chaque année)
-- ---------------------------------------------------------------------
create table public.counters (
  prefix  text not null,
  year    integer not null,
  value   integer not null default 0,
  primary key (prefix, year)
);

create or replace function public.next_number(p_prefix text) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_year integer := extract(year from (now() at time zone 'Africa/Dakar'))::integer;
  v_val  integer;
begin
  insert into public.counters (prefix, year, value) values (p_prefix, v_year, 1)
  on conflict (prefix, year) do update set value = public.counters.value + 1
  returning value into v_val;
  return p_prefix || '-' || v_year || '-' || lpad(v_val::text, 4, '0');
end $$;

-- ---------------------------------------------------------------------
-- 5. CLIENTS, VENTES, PAIEMENTS, GARANTIES
-- ---------------------------------------------------------------------
create table public.customers (
  id          uuid primary key default gen_random_uuid(),
  full_name   text not null,
  phone       text,
  email       text,
  address     text,
  notes       text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index idx_customers_name_trgm on public.customers using gin (full_name extensions.gin_trgm_ops);
create index idx_customers_phone on public.customers(phone);
create trigger trg_customers_updated before update on public.customers
  for each row execute function public.set_updated_at();

create table public.sales (
  id              uuid primary key default gen_random_uuid(),
  invoice_number  text not null unique,
  customer_id     uuid references public.customers(id) on delete set null, -- null = client de passage
  seller_id       uuid default auth.uid() references public.profiles(id),
  subtotal        numeric(14,0) not null default 0,
  discount        numeric(14,0) not null default 0 check (discount >= 0),
  total           numeric(14,0) not null default 0 check (total >= 0),
  paid_amount     numeric(14,0) not null default 0 check (paid_amount >= 0),
  status          public.sale_status not null default 'credit',
  notes           text,
  cancelled_at    timestamptz,
  cancelled_by    uuid references public.profiles(id),
  cancel_reason   text,
  created_at      timestamptz not null default now()
);
create index idx_sales_created  on public.sales(created_at desc);
create index idx_sales_customer on public.sales(customer_id);
create index idx_sales_seller   on public.sales(seller_id);
create index idx_sales_status   on public.sales(status);

create table public.sale_items (
  id               uuid primary key default gen_random_uuid(),
  sale_id          uuid not null references public.sales(id) on delete cascade,
  product_id       uuid references public.products(id),
  product_name     text not null,                       -- copie du nom au moment de la vente
  quantity         integer not null check (quantity > 0),
  unit_price       numeric(14,0) not null check (unit_price >= 0),
  unit_cost        numeric(14,0) not null default 0,    -- prix d'achat figé (pour le bénéfice)
  discount         numeric(14,0) not null default 0 check (discount >= 0),
  line_total       numeric(14,0) generated always as (quantity * unit_price - discount) stored,
  warranty_months  integer not null default 0
);
create index idx_sale_items_sale    on public.sale_items(sale_id);
create index idx_sale_items_product on public.sale_items(product_id);

create table public.payments (
  id          uuid primary key default gen_random_uuid(),
  sale_id     uuid not null references public.sales(id) on delete cascade,
  amount      numeric(14,0) not null check (amount > 0),
  method      public.payment_method not null,
  note        text,
  paid_at     timestamptz not null default now(),
  created_by  uuid default auth.uid() references public.profiles(id)
);
create index idx_payments_sale on public.payments(sale_id);
create index idx_payments_date on public.payments(paid_at desc);

-- Vérifie un paiement avant enregistrement
create or replace function public.check_payment() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_sale public.sales;
begin
  select * into v_sale from public.sales where id = new.sale_id for update;
  if v_sale.status = 'annulee' then
    raise exception 'Cette vente est annulée';
  end if;
  if new.amount > v_sale.total - v_sale.paid_amount then
    raise exception 'Le paiement dépasse le montant restant (% FCFA)', v_sale.total - v_sale.paid_amount;
  end if;
  return new;
end $$;
create trigger trg_check_payment before insert on public.payments
  for each row execute function public.check_payment();

-- Recalcule le montant payé et le statut de la vente
create or replace function public.recompute_sale_payment() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_sale uuid := coalesce(new.sale_id, old.sale_id);
begin
  update public.sales s set
    paid_amount = p.paid,
    status = case
      when s.cancelled_at is not null then 'annulee'::public.sale_status
      when p.paid >= s.total          then 'payee'::public.sale_status
      when p.paid > 0                 then 'partielle'::public.sale_status
      else 'credit'::public.sale_status end
  from (select coalesce(sum(amount), 0) as paid from public.payments where sale_id = v_sale) p
  where s.id = v_sale;
  return null;
end $$;
create trigger trg_recompute_payment after insert or update or delete on public.payments
  for each row execute function public.recompute_sale_payment();

create table public.warranties (
  id             uuid primary key default gen_random_uuid(),
  sale_id        uuid not null references public.sales(id) on delete cascade,
  sale_item_id   uuid references public.sale_items(id) on delete cascade,
  product_id     uuid references public.products(id),
  customer_id    uuid references public.customers(id) on delete set null,
  product_name   text not null,
  start_date     date not null default current_date,
  end_date       date not null,
  is_void        boolean not null default false
);
create index idx_warranties_end      on public.warranties(end_date);
create index idx_warranties_customer on public.warranties(customer_id);

-- ---------------------------------------------------------------------
-- 6. DEVIS
-- ---------------------------------------------------------------------
create table public.quotes (
  id                 uuid primary key default gen_random_uuid(),
  quote_number       text not null unique,
  customer_id        uuid references public.customers(id) on delete set null,
  created_by         uuid default auth.uid() references public.profiles(id),
  subtotal           numeric(14,0) not null default 0,
  discount           numeric(14,0) not null default 0 check (discount >= 0),
  total              numeric(14,0) not null default 0,
  status             public.quote_status not null default 'brouillon',
  valid_until        date,
  notes              text,
  converted_sale_id  uuid references public.sales(id),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create trigger trg_quotes_updated before update on public.quotes
  for each row execute function public.set_updated_at();

create table public.quote_items (
  id            uuid primary key default gen_random_uuid(),
  quote_id      uuid not null references public.quotes(id) on delete cascade,
  product_id    uuid not null references public.products(id),
  product_name  text not null,
  quantity      integer not null check (quantity > 0),
  unit_price    numeric(14,0) not null check (unit_price >= 0),
  discount      numeric(14,0) not null default 0 check (discount >= 0),
  line_total    numeric(14,0) generated always as (quantity * unit_price - discount) stored
);
create index idx_quote_items_quote on public.quote_items(quote_id);

create or replace function public.trg_quote_number() returns trigger
language plpgsql as $$
begin
  if new.quote_number is null or new.quote_number = '' then
    new.quote_number := public.next_number('DEV');
  end if;
  return new;
end $$;
-- (le champ est "not null" : l'application envoie '' pour déclencher la numérotation)
create trigger trg_quotes_number before insert on public.quotes
  for each row execute function public.trg_quote_number();

-- ---------------------------------------------------------------------
-- 7. FOURNISSEURS ET ACHATS
-- ---------------------------------------------------------------------
create table public.purchase_orders (
  id           uuid primary key default gen_random_uuid(),
  po_number    text not null unique,
  supplier_id  uuid not null references public.suppliers(id),
  status       public.po_status not null default 'brouillon',
  total        numeric(14,0) not null default 0,
  paid_amount  numeric(14,0) not null default 0,
  ordered_at   date not null default current_date,
  received_at  timestamptz,
  notes        text,
  created_by   uuid default auth.uid() references public.profiles(id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index idx_po_supplier on public.purchase_orders(supplier_id);
create trigger trg_po_updated before update on public.purchase_orders
  for each row execute function public.set_updated_at();

create table public.purchase_items (
  id           uuid primary key default gen_random_uuid(),
  purchase_id  uuid not null references public.purchase_orders(id) on delete cascade,
  product_id   uuid not null references public.products(id),
  quantity     integer not null check (quantity > 0),
  unit_cost    numeric(14,0) not null check (unit_cost >= 0),
  line_total   numeric(14,0) generated always as (quantity * unit_cost) stored
);
create index idx_purchase_items_po on public.purchase_items(purchase_id);

create or replace function public.trg_po_number() returns trigger
language plpgsql as $$
begin
  if new.po_number is null or new.po_number = '' then
    new.po_number := public.next_number('BC');
  end if;
  return new;
end $$;
create trigger trg_po_number before insert on public.purchase_orders
  for each row execute function public.trg_po_number();

create or replace function public.recompute_po_total() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_po uuid := coalesce(new.purchase_id, old.purchase_id);
begin
  update public.purchase_orders
     set total = coalesce((select sum(line_total) from public.purchase_items where purchase_id = v_po), 0)
   where id = v_po;
  return null;
end $$;
create trigger trg_po_total after insert or update or delete on public.purchase_items
  for each row execute function public.recompute_po_total();

create table public.supplier_payments (
  id           uuid primary key default gen_random_uuid(),
  supplier_id  uuid not null references public.suppliers(id),
  purchase_id  uuid references public.purchase_orders(id) on delete set null,
  amount       numeric(14,0) not null check (amount > 0),
  method       public.payment_method not null default 'especes',
  note         text,
  paid_at      timestamptz not null default now(),
  created_by   uuid default auth.uid() references public.profiles(id)
);
create index idx_supplier_payments_supplier on public.supplier_payments(supplier_id);

create or replace function public.recompute_po_paid() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_po uuid := coalesce(new.purchase_id, old.purchase_id);
begin
  if v_po is not null then
    update public.purchase_orders
       set paid_amount = coalesce((select sum(amount) from public.supplier_payments where purchase_id = v_po), 0)
     where id = v_po;
  end if;
  return null;
end $$;
create trigger trg_po_paid after insert or update or delete on public.supplier_payments
  for each row execute function public.recompute_po_paid();

-- ---------------------------------------------------------------------
-- 8. RÉPARATIONS ET SAV
-- ---------------------------------------------------------------------
create table public.repairs (
  id               uuid primary key default gen_random_uuid(),
  ticket_number    text not null unique,
  customer_id      uuid not null references public.customers(id),
  device           text not null,                 -- ex : "HP Pavilion 15"
  serial_number    text,
  issue            text not null,                 -- panne déclarée
  diagnosis        text,
  accessories      text,                          -- ex : chargeur, sacoche
  estimated_price  numeric(14,0) not null default 0 check (estimated_price >= 0),
  final_price      numeric(14,0) check (final_price >= 0),
  deposit          numeric(14,0) not null default 0 check (deposit >= 0),
  technician_id    uuid references public.profiles(id) on delete set null,
  status           public.repair_status not null default 'recu',
  received_at      timestamptz not null default now(),
  ready_at         timestamptz,
  delivered_at     timestamptz,
  notes            text,
  created_by       uuid default auth.uid() references public.profiles(id),
  updated_at       timestamptz not null default now()
);
create index idx_repairs_status   on public.repairs(status);
create index idx_repairs_customer on public.repairs(customer_id);

create table public.repair_status_history (
  id          uuid primary key default gen_random_uuid(),
  repair_id   uuid not null references public.repairs(id) on delete cascade,
  status      public.repair_status not null,
  changed_by  uuid default auth.uid() references public.profiles(id),
  changed_at  timestamptz not null default now()
);
create index idx_repair_history on public.repair_status_history(repair_id, changed_at);

create or replace function public.trg_repair_number() returns trigger
language plpgsql as $$
begin
  if new.ticket_number is null or new.ticket_number = '' then
    new.ticket_number := public.next_number('REP');
  end if;
  return new;
end $$;
create trigger trg_repair_number before insert on public.repairs
  for each row execute function public.trg_repair_number();

create or replace function public.repair_before_change() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'pret'  then new.ready_at := now(); end if;
    if new.status = 'livre' then new.delivered_at := now(); end if;
  end if;
  return new;
end $$;
create trigger trg_repair_before before insert or update on public.repairs
  for each row execute function public.repair_before_change();

create or replace function public.repair_log_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    insert into public.repair_status_history (repair_id, status) values (new.id, new.status);
  end if;
  return null;
end $$;
create trigger trg_repair_log after insert or update of status on public.repairs
  for each row execute function public.repair_log_status();

-- ---------------------------------------------------------------------
-- 9. DÉPENSES
-- ---------------------------------------------------------------------
create table public.expenses (
  id            uuid primary key default gen_random_uuid(),
  category      text not null check (category in
                  ('loyer','electricite','eau','internet','transport','salaires','fournitures','maintenance','autre')),
  amount        numeric(14,0) not null check (amount > 0),
  expense_date  date not null default current_date,
  note          text,
  created_by    uuid default auth.uid() references public.profiles(id),
  created_at    timestamptz not null default now()
);
create index idx_expenses_date on public.expenses(expense_date desc);

-- ---------------------------------------------------------------------
-- 10. OPÉRATIONS SÉCURISÉES (tout ou rien)
-- ---------------------------------------------------------------------

-- Crée une vente complète : facture, lignes, stock, paiements, garanties.
-- p_items    : [{"product_id":"...","quantity":1,"unit_price":450000,"discount":0}]
-- p_payments : [{"method":"wave","amount":200000}]
create or replace function public.create_sale(
  p_customer_id uuid,
  p_items       jsonb,
  p_discount    numeric default 0,
  p_payments    jsonb   default '[]'::jsonb,
  p_notes       text    default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_sale_id uuid; v_item jsonb; v_prod public.products; v_pay jsonb;
  v_qty integer; v_price numeric; v_ldisc numeric; v_ltotal numeric;
  v_subtotal numeric := 0; v_total numeric; v_paid numeric := 0; v_amount numeric;
  v_item_id uuid;
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'Le panier est vide';
  end if;
  if coalesce(p_discount, 0) < 0 then raise exception 'Remise invalide'; end if;

  insert into public.sales (invoice_number, customer_id, seller_id, notes)
  values (public.next_number('FAC'), p_customer_id, auth.uid(), p_notes)
  returning id into v_sale_id;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'quantity')::integer;
    if v_qty is null or v_qty <= 0 then raise exception 'Quantité invalide'; end if;

    select * into v_prod from public.products
     where id = (v_item->>'product_id')::uuid and is_active for update;
    if not found then raise exception 'Produit introuvable'; end if;
    if v_prod.quantity < v_qty then
      raise exception 'Stock insuffisant pour « % » (disponible : %)', v_prod.name, v_prod.quantity;
    end if;

    v_price  := coalesce((v_item->>'unit_price')::numeric, v_prod.sale_price);
    v_ldisc  := coalesce((v_item->>'discount')::numeric, 0);
    v_ltotal := v_qty * v_price - v_ldisc;
    if v_price < 0 or v_ldisc < 0 or v_ltotal < 0 then
      raise exception 'Prix ou remise invalide pour « % »', v_prod.name;
    end if;

    insert into public.sale_items
      (sale_id, product_id, product_name, quantity, unit_price, unit_cost, discount, warranty_months)
    values
      (v_sale_id, v_prod.id, v_prod.name, v_qty, v_price, v_prod.purchase_price, v_ldisc, v_prod.warranty_months)
    returning id into v_item_id;

    insert into public.stock_movements (product_id, movement_type, delta, reason, ref_type, ref_id)
    values (v_prod.id, 'sortie', -v_qty, 'Vente', 'sale', v_sale_id);

    if v_prod.warranty_months > 0 then
      insert into public.warranties (sale_id, sale_item_id, product_id, customer_id, product_name, start_date, end_date)
      values (v_sale_id, v_item_id, v_prod.id, p_customer_id, v_prod.name, current_date,
              (current_date + make_interval(months => v_prod.warranty_months))::date);
    end if;

    v_subtotal := v_subtotal + v_ltotal;
  end loop;

  v_total := v_subtotal - coalesce(p_discount, 0);
  if v_total < 0 then raise exception 'La remise dépasse le total'; end if;
  update public.sales
     set subtotal = v_subtotal, discount = coalesce(p_discount, 0), total = v_total
   where id = v_sale_id;

  for v_pay in select * from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb)) loop
    v_amount := coalesce((v_pay->>'amount')::numeric, 0);
    if v_amount > 0 then
      insert into public.payments (sale_id, amount, method)
      values (v_sale_id, v_amount, (v_pay->>'method')::public.payment_method);
      v_paid := v_paid + v_amount;
    end if;
  end loop;

  if v_paid < v_total and p_customer_id is null then
    raise exception 'Choisissez un client pour une vente à crédit ou un paiement partiel';
  end if;

  return v_sale_id;
end $$;

-- Enregistre un paiement sur une vente (crédit client)
create or replace function public.add_payment(
  p_sale_id uuid, p_amount numeric, p_method public.payment_method, p_note text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;
  insert into public.payments (sale_id, amount, method, note)
  values (p_sale_id, p_amount, p_method, p_note) returning id into v_id;
  return v_id;
end $$;

-- Encaisse un montant sur la dette d'un client (ventes les plus anciennes d'abord)
create or replace function public.pay_customer_debt(
  p_customer_id uuid, p_amount numeric, p_method public.payment_method
) returns numeric
language plpgsql security definer set search_path = public as $$
declare v_left numeric := p_amount; v_sale record; v_part numeric;
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Montant invalide'; end if;
  for v_sale in
    select id, total - paid_amount as due from public.sales
     where customer_id = p_customer_id and status in ('credit', 'partielle')
     order by created_at
  loop
    exit when v_left <= 0;
    v_part := least(v_left, v_sale.due);
    insert into public.payments (sale_id, amount, method, note)
    values (v_sale.id, v_part, p_method, 'Règlement de dette');
    v_left := v_left - v_part;
  end loop;
  if v_left > 0 then
    raise exception 'Le montant dépasse la dette du client (% FCFA en trop)', v_left;
  end if;
  return p_amount;
end $$;

-- Annule une vente (admin) : le stock est remis, les garanties sont annulées
create or replace function public.cancel_sale(p_sale_id uuid, p_reason text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare v_sale public.sales; v_item record;
begin
  if not public.is_admin() then raise exception 'Réservé à l''administrateur'; end if;
  select * into v_sale from public.sales where id = p_sale_id for update;
  if not found then raise exception 'Vente introuvable'; end if;
  if v_sale.status = 'annulee' then raise exception 'Cette vente est déjà annulée'; end if;

  for v_item in select product_id, quantity from public.sale_items where sale_id = p_sale_id loop
    if v_item.product_id is not null then
      insert into public.stock_movements (product_id, movement_type, delta, reason, ref_type, ref_id)
      values (v_item.product_id, 'entree', v_item.quantity, 'Annulation de vente', 'cancel', p_sale_id);
    end if;
  end loop;

  update public.sales
     set status = 'annulee', cancelled_at = now(), cancelled_by = auth.uid(), cancel_reason = p_reason
   where id = p_sale_id;
  update public.warranties set is_void = true where sale_id = p_sale_id;
end $$;

-- Transforme un devis en vente
create or replace function public.convert_quote_to_sale(
  p_quote_id uuid, p_payments jsonb default '[]'::jsonb
) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_q public.quotes; v_items jsonb; v_sale uuid;
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;
  select * into v_q from public.quotes where id = p_quote_id for update;
  if not found then raise exception 'Devis introuvable'; end if;
  if v_q.status = 'converti' then raise exception 'Ce devis est déjà converti en vente'; end if;

  select jsonb_agg(jsonb_build_object(
           'product_id', product_id, 'quantity', quantity,
           'unit_price', unit_price, 'discount', discount))
    into v_items from public.quote_items where quote_id = p_quote_id;

  v_sale := public.create_sale(v_q.customer_id, v_items, v_q.discount, p_payments, v_q.notes);
  update public.quotes set status = 'converti', converted_sale_id = v_sale where id = p_quote_id;
  return v_sale;
end $$;

-- Réceptionne une commande fournisseur : le stock augmente (admin)
create or replace function public.receive_purchase(p_purchase_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_po public.purchase_orders; v_item record;
begin
  if not public.is_admin() then raise exception 'Réservé à l''administrateur'; end if;
  select * into v_po from public.purchase_orders where id = p_purchase_id for update;
  if not found then raise exception 'Commande introuvable'; end if;
  if v_po.status in ('recu', 'annule') then raise exception 'Cette commande ne peut plus être réceptionnée'; end if;

  for v_item in select product_id, quantity, unit_cost from public.purchase_items where purchase_id = p_purchase_id loop
    insert into public.stock_movements (product_id, movement_type, delta, reason, ref_type, ref_id)
    values (v_item.product_id, 'entree', v_item.quantity, 'Réception ' || v_po.po_number, 'purchase', p_purchase_id);
    update public.products set purchase_price = v_item.unit_cost where id = v_item.product_id;
  end loop;

  update public.purchase_orders set status = 'recu', received_at = now() where id = p_purchase_id;
end $$;

-- ---------------------------------------------------------------------
-- 11. STATISTIQUES POUR LE TABLEAU DE BORD
-- ---------------------------------------------------------------------
create or replace function public.dashboard_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_admin boolean := public.is_admin();
  v_today date := (now() at time zone 'Africa/Dakar')::date;
  v_week  date := date_trunc('week',  (now() at time zone 'Africa/Dakar'))::date;
  v_month date := date_trunc('month', (now() at time zone 'Africa/Dakar'))::date;
  ca_j numeric; ca_s numeric; ca_m numeric; n_j bigint; n_s bigint; n_m bigint;
  pr_j numeric; pr_m numeric;
  v_low bigint; v_out bigint; v_rep bigint; v_cred numeric; v_cred_n bigint;
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;

  select
    coalesce(sum(total) filter (where d >= v_today), 0),
    coalesce(sum(total) filter (where d >= v_week), 0),
    coalesce(sum(total) filter (where d >= v_month), 0),
    count(*) filter (where d >= v_today),
    count(*) filter (where d >= v_week),
    count(*) filter (where d >= v_month),
    coalesce(sum(total - cost) filter (where d >= v_today), 0),
    coalesce(sum(total - cost) filter (where d >= v_month), 0)
  into ca_j, ca_s, ca_m, n_j, n_s, n_m, pr_j, pr_m
  from (
    select s.total, (s.created_at at time zone 'Africa/Dakar')::date as d,
           coalesce((select sum(si.unit_cost * si.quantity) from public.sale_items si where si.sale_id = s.id), 0) as cost
      from public.sales s
     where s.status <> 'annulee'
       and s.created_at >= (least(v_week, v_month)::timestamp at time zone 'Africa/Dakar')
  ) x;

  select count(*) filter (where quantity > 0 and quantity <= low_stock_threshold),
         count(*) filter (where quantity = 0)
    into v_low, v_out from public.products where is_active;

  select count(*) into v_rep from public.repairs where status <> 'livre';

  select coalesce(sum(total - paid_amount), 0), count(distinct customer_id)
    into v_cred, v_cred_n from public.sales where status in ('credit', 'partielle');

  return jsonb_build_object(
    'ca_jour', ca_j, 'ca_semaine', ca_s, 'ca_mois', ca_m,
    'ventes_jour', n_j, 'ventes_semaine', n_s, 'ventes_mois', n_m,
    'benefice_jour', case when v_admin then pr_j else null end,
    'benefice_mois', case when v_admin then pr_m else null end,
    'stock_faible', v_low, 'rupture', v_out,
    'reparations_en_cours', v_rep,
    'credits_impayes', v_cred, 'credits_clients', v_cred_n
  );
end $$;

-- Ventes jour par jour (graphique des 30 derniers jours, jours vides inclus)
create or replace function public.sales_last_days(p_days integer default 30)
returns table (day date, sales_count bigint, revenue numeric)
language plpgsql stable security definer set search_path = public as $$
declare v_today date := (now() at time zone 'Africa/Dakar')::date;
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;
  return query
  select g.d::date, count(s.id), coalesce(sum(s.total), 0)
    from generate_series(v_today - (p_days - 1), v_today, interval '1 day') as g(d)
    left join public.sales s
      on (s.created_at at time zone 'Africa/Dakar')::date = g.d::date and s.status <> 'annulee'
   group by g.d order by g.d;
end $$;

-- Produits les plus vendus
create or replace function public.top_products(p_days integer default 30, p_limit integer default 5)
returns table (product_id uuid, name text, qty bigint, revenue numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Accès refusé'; end if;
  return query
  select si.product_id, max(si.product_name), sum(si.quantity)::bigint, sum(si.line_total)
    from public.sale_items si join public.sales s on s.id = si.sale_id
   where s.status <> 'annulee' and s.created_at >= now() - make_interval(days => p_days)
   group by si.product_id order by 3 desc limit p_limit;
end $$;

-- ---------------------------------------------------------------------
-- 12. VUES (fenêtres sur les données)
-- Ces vues s'exécutent avec les droits du propriétaire ; chacune vérifie
-- elle-même qui a le droit de la lire (is_staff / is_admin).
-- ---------------------------------------------------------------------

-- Produits SANS prix d'achat : c'est ce que lisent les vendeurs
create view public.v_products_vendeur as
select id, name, category_id, brand, model, serial_number, description, sale_price,
       quantity, low_stock_threshold, photo_url, supplier_id, warranty_months,
       is_public, is_active, created_at, updated_at,
       case when quantity = 0 then 'rupture'
            when quantity <= low_stock_threshold then 'faible'
            else 'ok' end as stock_status
  from public.products
 where public.is_staff();

-- Lignes de vente SANS prix d'achat
create view public.v_sale_items as
select id, sale_id, product_id, product_name, quantity, unit_price, discount, line_total, warranty_months
  from public.sale_items
 where public.is_staff();

-- Produits en alerte de stock
create view public.v_stock_alerts as
select id, name, brand, model, quantity, low_stock_threshold,
       case when quantity = 0 then 'rupture' else 'faible' end as stock_status
  from public.products
 where is_active and quantity <= low_stock_threshold and public.is_staff();

-- Dette de chaque client
create view public.v_customer_balances as
select c.id as customer_id, c.full_name, c.phone,
       coalesce(sum(s.total - s.paid_amount) filter (where s.status in ('credit', 'partielle')), 0) as balance_due,
       count(s.id) filter (where s.status in ('credit', 'partielle')) as unpaid_sales
  from public.customers c
  left join public.sales s on s.customer_id = c.id
 where public.is_staff()
 group by c.id;

-- Dette envers chaque fournisseur (admin)
create view public.v_supplier_balances as
select sp.id as supplier_id, sp.name, sp.phone,
       coalesce(sum(po.total) filter (where po.status = 'recu'), 0) as total_received,
       coalesce(sum(po.paid_amount), 0) as total_paid,
       coalesce(sum(po.total) filter (where po.status = 'recu'), 0) - coalesce(sum(po.paid_amount), 0) as balance_due
  from public.suppliers sp
  left join public.purchase_orders po on po.supplier_id = sp.id
 where public.is_admin()
 group by sp.id;

-- Bénéfice par vente (admin)
create view public.v_sales_profit as
select s.id as sale_id, s.invoice_number, s.created_at, s.seller_id, s.total,
       coalesce(c.cost, 0) as cost, s.total - coalesce(c.cost, 0) as profit
  from public.sales s
  left join lateral (select sum(unit_cost * quantity) as cost from public.sale_items where sale_id = s.id) c on true
 where s.status <> 'annulee' and public.is_admin();

-- Stock valorisé (admin)
create view public.v_stock_value as
select coalesce(sum(quantity * purchase_price), 0) as value_at_cost,
       coalesce(sum(quantity * sale_price), 0)     as value_at_sale,
       coalesce(sum(quantity), 0)                  as units
  from public.products
 where is_active and public.is_admin();

-- Catalogue de la vitrine publique : lisible SANS connexion, sans prix d'achat
create view public.v_catalogue_public as
select p.id, p.name, p.brand, p.model, p.description, p.sale_price, p.photo_url,
       p.warranty_months, c.name as category, c.slug as category_slug
  from public.products p
  left join public.categories c on c.id = p.category_id
 where p.is_active and p.is_public and p.quantity > 0;

-- ---------------------------------------------------------------------
-- 13. SÉCURITÉ : RLS (Row Level Security)
-- ---------------------------------------------------------------------
alter table public.profiles              enable row level security;
alter table public.shop_settings         enable row level security;
alter table public.categories            enable row level security;
alter table public.suppliers             enable row level security;
alter table public.products              enable row level security;
alter table public.stock_movements       enable row level security;
alter table public.counters              enable row level security;
alter table public.customers             enable row level security;
alter table public.sales                 enable row level security;
alter table public.sale_items            enable row level security;
alter table public.payments              enable row level security;
alter table public.warranties            enable row level security;
alter table public.quotes                enable row level security;
alter table public.quote_items           enable row level security;
alter table public.purchase_orders       enable row level security;
alter table public.purchase_items        enable row level security;
alter table public.supplier_payments     enable row level security;
alter table public.repairs               enable row level security;
alter table public.repair_status_history enable row level security;
alter table public.expenses              enable row level security;

-- Profils
create policy "profiles_lecture" on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_staff());
create policy "profiles_modif_admin" on public.profiles for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Réglages boutique et catégories : lisibles par tous (vitrine), modifiables par l'admin
create policy "settings_lecture" on public.shop_settings for select to anon, authenticated using (true);
create policy "settings_modif"   on public.shop_settings for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "categories_lecture" on public.categories for select to anon, authenticated using (true);
create policy "categories_admin"   on public.categories for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Admin uniquement
create policy "suppliers_admin"         on public.suppliers         for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "products_admin"          on public.products          for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "purchase_orders_admin"   on public.purchase_orders   for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "purchase_items_admin"    on public.purchase_items    for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "supplier_payments_admin" on public.supplier_payments for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "expenses_admin"          on public.expenses          for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "sale_items_admin"        on public.sale_items        for select to authenticated using (public.is_admin());

-- Mouvements de stock : lecture pour tous, ajustement manuel par l'admin
create policy "movements_lecture" on public.stock_movements for select to authenticated using (public.is_staff());
create policy "movements_admin"   on public.stock_movements for insert to authenticated with check (public.is_admin());

-- Clients
create policy "customers_lecture"   on public.customers for select to authenticated using (public.is_staff());
create policy "customers_creation"  on public.customers for insert to authenticated with check (public.is_staff());
create policy "customers_modif"     on public.customers for update to authenticated using (public.is_staff()) with check (public.is_staff());
create policy "customers_suppr"     on public.customers for delete to authenticated using (public.is_admin());

-- Ventes, paiements, garanties : lecture seule (l'écriture passe par les fonctions sécurisées)
create policy "sales_lecture"      on public.sales      for select to authenticated using (public.is_staff());
create policy "payments_lecture"   on public.payments   for select to authenticated using (public.is_staff());
create policy "warranties_lecture" on public.warranties for select to authenticated using (public.is_staff());

-- Devis
create policy "quotes_staff"        on public.quotes      for select to authenticated using (public.is_staff());
create policy "quotes_creation"     on public.quotes      for insert to authenticated with check (public.is_staff());
create policy "quotes_modif"        on public.quotes      for update to authenticated using (public.is_staff() and status <> 'converti') with check (public.is_staff());
create policy "quotes_suppr"        on public.quotes      for delete to authenticated using (public.is_admin());
create policy "quote_items_lecture" on public.quote_items for select to authenticated using (public.is_staff());
create policy "quote_items_ecrit"   on public.quote_items for all    to authenticated using (public.is_staff()) with check (public.is_staff());

-- Réparations
create policy "repairs_lecture"  on public.repairs for select to authenticated using (public.is_staff());
create policy "repairs_creation" on public.repairs for insert to authenticated with check (public.is_staff());
create policy "repairs_modif"    on public.repairs for update to authenticated using (public.is_staff()) with check (public.is_staff());
create policy "repairs_suppr"    on public.repairs for delete to authenticated using (public.is_admin());
create policy "repair_history_lecture" on public.repair_status_history for select to authenticated using (public.is_staff());

-- "counters" n'a aucune règle : seule la fonction next_number() y touche.

-- ---------------------------------------------------------------------
-- 14. DROITS D'ACCÈS AUX VUES ET FONCTIONS
-- ---------------------------------------------------------------------
revoke all on public.v_products_vendeur, public.v_sale_items, public.v_stock_alerts,
              public.v_customer_balances, public.v_supplier_balances,
              public.v_sales_profit, public.v_stock_value from anon;
grant select on public.v_catalogue_public to anon, authenticated;

-- Aucune fonction n'est appelable sans être connecté
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 15. STOCKAGE DES IMAGES (photos produits, logo)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('boutique', 'boutique', true)
on conflict (id) do nothing;

create policy "boutique_lecture" on storage.objects for select
  using (bucket_id = 'boutique');
create policy "boutique_ajout" on storage.objects for insert to authenticated
  with check (bucket_id = 'boutique' and public.is_admin());
create policy "boutique_modif" on storage.objects for update to authenticated
  using (bucket_id = 'boutique' and public.is_admin());
create policy "boutique_suppr" on storage.objects for delete to authenticated
  using (bucket_id = 'boutique' and public.is_admin());
