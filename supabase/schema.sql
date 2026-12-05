-- AMC Desk direct-table Supabase schema.
-- This file creates no demo records and includes an authenticated tenant-registration function.

create extension if not exists pgcrypto;

create table if not exists public.tenants (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  owner_name text not null,
  city text not null default '',
  business_phone text,
  business_email text,
  address text,
  custom_domain text unique,
  slug text not null unique,
  logo_url text,
  gstin text,
  upi_id text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.tenants
  add column if not exists business_phone text,
  add column if not exists business_email text,
  add column if not exists address text;

create table if not exists public.tenant_memberships (
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'owner' check (role in ('owner', 'admin', 'manager', 'technician', 'accountant')),
  created_at timestamptz not null default now(),
  primary key (tenant_id, user_id)
);

create or replace function public.create_tenant(p_name text, p_owner_name text, p_city text default '')
returns public.tenants
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  actor_id uuid := auth.uid();
  base_slug text;
  candidate_slug text;
  slug_suffix integer := 1;
  created_tenant public.tenants;
begin
  if actor_id is null then
    raise exception using errcode = '42501', message = 'Authentication is required to register a company.';
  end if;
  if nullif(btrim(p_name), '') is null or nullif(btrim(p_owner_name), '') is null then
    raise exception using errcode = '22023', message = 'Company name and admin name are required.';
  end if;
  if length(btrim(p_name)) > 160 or length(btrim(p_owner_name)) > 160 or length(coalesce(p_city, '')) > 120 then
    raise exception using errcode = '22023', message = 'Company, admin, or city details exceed their allowed length.';
  end if;

  base_slug := trim(both '-' from regexp_replace(lower(btrim(p_name)), '[^a-z0-9]+', '-', 'g'));
  if base_slug = '' then
    base_slug := 'company';
  end if;

  loop
    candidate_slug := left(base_slug, 40);
    if slug_suffix > 1 then
      candidate_slug := left(base_slug, 40 - length(slug_suffix::text) - 1) || '-' || slug_suffix::text;
    end if;
    begin
      insert into public.tenants (name, owner_name, city, business_email, slug)
      values (
        btrim(p_name),
        btrim(p_owner_name),
        coalesce(btrim(p_city), ''),
        auth.jwt() ->> 'email',
        candidate_slug
      )
      returning * into created_tenant;
      exit;
    exception when unique_violation then
      if not exists (select 1 from public.tenants where slug = candidate_slug) then
        raise;
      end if;
      slug_suffix := slug_suffix + 1;
    end;
  end loop;

  insert into public.tenant_memberships (tenant_id, user_id, role)
  values (created_tenant.id, actor_id, 'owner');

  perform public.seed_workspace_menu_items(created_tenant.id);

  return created_tenant;
end;
$$;

create table if not exists public.customers (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_code text not null,
  full_name text not null,
  phone text not null,
  whatsapp_phone_e164 text,
  whatsapp_opt_in boolean not null default false,
  email text,
  address text,
  area text,
  city text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, customer_code)
);

alter table public.customers
  add column if not exists whatsapp_phone_e164 text,
  add column if not exists whatsapp_opt_in boolean not null default false,
  add column if not exists sms_opt_in boolean not null default false,
  add column if not exists sms_opt_in_at timestamptz;

update public.customers as customer
set whatsapp_phone_e164 = case
  when left(customer.phone, 1) = '+'
    and length(normalized.digits) between 8 and 15 then '+' || normalized.digits
  when left(customer.phone, 2) = '00'
    and length(normalized.digits) between 10 and 17 then '+' || substr(normalized.digits, 3)
  when length(normalized.digits) = 10 then '+91' || normalized.digits
  when length(normalized.digits) = 11 and left(normalized.digits, 1) = '0'
    then '+91' || substr(normalized.digits, 2)
  when length(normalized.digits) between 11 and 15 then '+' || normalized.digits
  else null
end
from (
  select id, regexp_replace(phone, '[^0-9]', '', 'g') as digits
  from public.customers
) as normalized
where customer.id = normalized.id
  and customer.whatsapp_phone_e164 is null;

create table if not exists public.purifier_units (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  model text not null,
  serial_number text not null,
  installed_at date,
  input_tds integer check (input_tds is null or input_tds >= 0),
  output_tds integer check (output_tds is null or output_tds >= 0),
  next_filter_due date,
  filter_lifecycle jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  unique (tenant_id, serial_number)
);

create table if not exists public.technicians (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  full_name text not null,
  phone text,
  area text,
  pin_code text,
  is_active boolean not null default true,
  van_stock jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, phone)
);

create table if not exists public.service_jobs (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  purifier_unit_id uuid,
  technician_id uuid,
  job_number text not null,
  service_type text not null check (service_type in ('Installation', 'Routine Filter Change', 'Breakdown Repair', 'AMC Visit')),
  status text not null default 'Scheduled' check (status in ('Scheduled', 'Technician En Route', 'In Progress', 'Completed', 'Cancelled')),
  scheduled_at timestamptz not null,
  input_tds integer check (input_tds is null or input_tds >= 0),
  output_tds integer check (output_tds is null or output_tds >= 0),
  spare_parts jsonb not null default '[]'::jsonb,
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, job_number)
);

create table if not exists public.amc_contracts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  purifier_unit_id uuid,
  contract_number text not null,
  tier text not null check (tier in ('Basic', 'Comprehensive', 'Gold')),
  starts_on date not null,
  ends_on date not null,
  amount numeric(12,2) not null default 0 check (amount >= 0),
  status text not null default 'Active' check (status in ('Active', 'Expiring soon', 'Expired')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, contract_number),
  check (ends_on >= starts_on)
);

create table if not exists public.inventory_spares (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  sku text not null,
  name text not null,
  quantity integer not null default 0 check (quantity >= 0),
  minimum_quantity integer not null default 0 check (minimum_quantity >= 0),
  unit_cost numeric(12,2) not null default 0 check (unit_cost >= 0),
  unit text not null default 'pcs',
  updated_at timestamptz not null default now(),
  unique (tenant_id, sku)
);

create table if not exists public.inventory_transactions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  spare_id uuid not null,
  service_job_id uuid,
  quantity_change integer not null check (quantity_change <> 0),
  reason text not null,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.ro_catalog (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  name text not null,
  category text not null,
  mrp numeric(12,2) not null default 0 check (mrp >= 0),
  dealer_price numeric(12,2) not null default 0 check (dealer_price >= 0),
  stock_quantity integer not null default 0 check (stock_quantity >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, name)
);

create table if not exists public.invoices (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  invoice_number text not null,
  description text not null,
  subtotal numeric(12,2) not null default 0 check (subtotal >= 0),
  gst_amount numeric(12,2) not null default 0 check (gst_amount >= 0),
  total numeric(12,2) not null default 0 check (total >= 0),
  status text not null default 'Pending' check (status in ('Paid', 'Pending', 'Overdue', 'Cancelled')),
  issued_at date not null default current_date,
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, invoice_number)
);

create table if not exists public.whatsapp_messages (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  direction text not null check (direction in ('inbound', 'outbound')),
  body text not null,
  sent_at timestamptz not null default now(),
  delivery_status text not null default 'queued' check (delivery_status in ('queued', 'sent', 'delivered', 'read', 'failed')),
  external_message_id text,
  created_at timestamptz not null default now(),
  unique (tenant_id, external_message_id)
);

create table if not exists public.notification_rules (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  name text not null,
  channel text not null check (channel in ('whatsapp', 'email', 'sms', 'in_app')),
  trigger_type text not null,
  is_enabled boolean not null default false,
  message_template text,
  settings jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, name)
);

create table if not exists public.sms_messages (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  notification_rule_id uuid,
  direction text not null default 'outbound' check (direction = 'outbound'),
  body text not null,
  delivery_status text not null default 'queued' check (delivery_status in ('queued', 'sent', 'failed')),
  provider_message_id text,
  automation_key text,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (tenant_id, automation_key),
  unique (tenant_id, provider_message_id)
);

create table if not exists public.workspace_menu_items (
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  view_key text not null check (view_key in (
    'Dashboard', 'WhatsApp Inbox', 'WhatsApp Automation', 'SERVICE STATUS', 'Customers 360',
    'Services & Jobs', 'Service Calendar', 'AMC Management', 'Technicians', 'Inventory Spares',
    'RO Sales & Catalog', 'Invoices & Billing', 'Business Reports', 'Business Settings', 'SMS Messages'
  )),
  label text not null,
  icon_name text not null,
  sort_order smallint not null,
  is_enabled boolean not null default true,
  visible_roles text[] not null default array['owner', 'admin', 'manager'],
  primary key (tenant_id, view_key),
  check (cardinality(visible_roles) > 0),
  check (visible_roles <@ array['owner', 'admin', 'manager', 'technician', 'accountant']::text[])
);

create or replace function public.seed_workspace_menu_items(p_tenant_id uuid)
returns void
language sql
security definer
set search_path = pg_catalog, public
as $$
  insert into public.workspace_menu_items (tenant_id, view_key, label, icon_name, sort_order, visible_roles)
  values
    (p_tenant_id, 'Dashboard', 'Dashboard', 'LayoutDashboard', 0, array['owner','admin','manager','technician','accountant']),
    (p_tenant_id, 'Services & Jobs', 'Services & Jobs', 'ClipboardList', 10, array['owner','admin','manager','technician']),
    (p_tenant_id, 'Customers 360', 'Customers 360', 'Users', 20, array['owner','admin','manager']),
    (p_tenant_id, 'WhatsApp Inbox', 'WhatsApp Inbox', 'MessageCircle', 30, array['owner','admin','manager']),
    (p_tenant_id, 'SMS Messages', 'SMS Messages', 'Send', 35, array['owner','admin','manager']),
    (p_tenant_id, 'WhatsApp Automation', 'Notification Automation', 'Activity', 40, array['owner','admin','manager']),
    (p_tenant_id, 'SERVICE STATUS', 'Service Status', 'Gauge', 50, array['owner','admin','manager','technician']),
    (p_tenant_id, 'Service Calendar', 'Service Calendar', 'CalendarDays', 60, array['owner','admin','manager','technician']),
    (p_tenant_id, 'AMC Management', 'AMC Management', 'ShieldCheck', 70, array['owner','admin','manager']),
    (p_tenant_id, 'Technicians', 'Technicians', 'Wrench', 80, array['owner','admin','manager']),
    (p_tenant_id, 'Inventory Spares', 'Inventory Spares', 'Package', 90, array['owner','admin','manager']),
    (p_tenant_id, 'RO Sales & Catalog', 'RO Sales & Catalog', 'ShoppingBag', 100, array['owner','admin','manager']),
    (p_tenant_id, 'Invoices & Billing', 'Invoices & Billing', 'CreditCard', 110, array['owner','admin','manager','accountant']),
    (p_tenant_id, 'Business Reports', 'Business Reports', 'BarChart3', 120, array['owner','admin','manager','accountant']),
    (p_tenant_id, 'Business Settings', 'Business Settings', 'Settings', 130, array['owner','admin','manager'])
  on conflict (tenant_id, view_key) do nothing;
$$;
revoke all on function public.seed_workspace_menu_items(uuid) from public, anon, authenticated;

do $$
declare
  tenant_row record;
begin
  for tenant_row in select id from public.tenants loop
    perform public.seed_workspace_menu_items(tenant_row.id);
  end loop;
end
$$;

create table if not exists public.service_readings (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  customer_id uuid not null,
  purifier_unit_id uuid,
  service_job_id uuid,
  input_tds integer not null check (input_tds >= 0),
  output_tds integer not null check (output_tds >= 0),
  notes text,
  recorded_at timestamptz not null default now(),
  created_by uuid references auth.users(id) on delete set null
);

create unique index if not exists customers_tenant_id_id_uq on public.customers (tenant_id, id);
create unique index if not exists purifier_units_tenant_id_id_uq on public.purifier_units (tenant_id, id);
create unique index if not exists technicians_tenant_id_id_uq on public.technicians (tenant_id, id);
create unique index if not exists service_jobs_tenant_id_id_uq on public.service_jobs (tenant_id, id);
create unique index if not exists inventory_spares_tenant_id_id_uq on public.inventory_spares (tenant_id, id);

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'sms_messages_customer_tenant_fk') then
    alter table public.sms_messages
      add constraint sms_messages_customer_tenant_fk
      foreign key (tenant_id, customer_id)
      references public.customers (tenant_id, id)
      on delete cascade;
  end if;
end
$$;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'purifier_units_customer_tenant_fk') then
    alter table public.purifier_units add constraint purifier_units_customer_tenant_fk
      foreign key (tenant_id, customer_id) references public.customers (tenant_id, id) on delete cascade;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'service_jobs_customer_tenant_fk') then
    alter table public.service_jobs add constraint service_jobs_customer_tenant_fk
      foreign key (tenant_id, customer_id) references public.customers (tenant_id, id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'service_jobs_technician_tenant_fk') then
    alter table public.service_jobs add constraint service_jobs_technician_tenant_fk
      foreign key (tenant_id, technician_id) references public.technicians (tenant_id, id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'amc_contracts_customer_tenant_fk') then
    alter table public.amc_contracts add constraint amc_contracts_customer_tenant_fk
      foreign key (tenant_id, customer_id) references public.customers (tenant_id, id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'invoices_customer_tenant_fk') then
    alter table public.invoices add constraint invoices_customer_tenant_fk
      foreign key (tenant_id, customer_id) references public.customers (tenant_id, id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'whatsapp_messages_customer_tenant_fk') then
    alter table public.whatsapp_messages add constraint whatsapp_messages_customer_tenant_fk
      foreign key (tenant_id, customer_id) references public.customers (tenant_id, id) on delete cascade;
  end if;
end
$$;

create index if not exists customers_tenant_name_idx on public.customers (tenant_id, full_name, id);
create index if not exists customers_tenant_phone_idx on public.customers (tenant_id, phone);
create index if not exists customers_tenant_whatsapp_phone_idx on public.customers (tenant_id, whatsapp_phone_e164);
create index if not exists technicians_tenant_active_idx on public.technicians (tenant_id, is_active, full_name);
create index if not exists service_jobs_tenant_schedule_idx on public.service_jobs (tenant_id, scheduled_at desc, id);
create index if not exists service_jobs_tenant_status_idx on public.service_jobs (tenant_id, status, scheduled_at);
create index if not exists amc_contracts_tenant_end_idx on public.amc_contracts (tenant_id, ends_on, status);
create index if not exists inventory_spares_tenant_name_idx on public.inventory_spares (tenant_id, name);
create index if not exists invoices_tenant_issued_idx on public.invoices (tenant_id, issued_at desc, id);
create index if not exists whatsapp_messages_tenant_sent_idx on public.whatsapp_messages (tenant_id, sent_at desc, id);

alter table public.tenants enable row level security;
alter table public.tenant_memberships enable row level security;

-- Replace policies left by an older schema or earlier app version.
drop policy if exists tenant_self_read on public.tenants;
drop policy if exists tenant_self_update on public.tenants;
drop policy if exists tenant_insert on public.tenants;
drop policy if exists tenant_isolation on public.tenants;
drop policy if exists tenant_read on public.tenants;
drop policy if exists tenant_create on public.tenants;
drop policy if exists tenant_update on public.tenants;

drop policy if exists tenant_self_read on public.tenant_memberships;
drop policy if exists tenant_isolation on public.tenant_memberships;
drop policy if exists membership_read on public.tenant_memberships;
drop policy if exists membership_create on public.tenant_memberships;
drop policy if exists membership_manage on public.tenant_memberships;
drop policy if exists membership_delete on public.tenant_memberships;

drop policy if exists tenant_read on public.tenants;
create policy tenant_read on public.tenants
  for select to authenticated
  using (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = tenants.id and m.user_id = auth.uid()
  ));

drop policy if exists tenant_update on public.tenants;
create policy tenant_update on public.tenants
  for update to authenticated
  using (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = tenants.id
      and m.user_id = auth.uid()
      and m.role in ('owner', 'admin', 'manager')
  ))
  with check (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = tenants.id
      and m.user_id = auth.uid()
      and m.role in ('owner', 'admin', 'manager')
  ));

drop policy if exists membership_read on public.tenant_memberships;
create policy membership_read on public.tenant_memberships
  for select to authenticated
  using (user_id = auth.uid());

drop policy if exists membership_manage on public.tenant_memberships;
create policy membership_manage on public.tenant_memberships
  for update to authenticated
  using (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = tenant_memberships.tenant_id
      and m.user_id = auth.uid()
      and m.role in ('owner', 'admin')
  ))
  with check (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = tenant_memberships.tenant_id
      and m.user_id = auth.uid()
      and m.role = 'owner'
  ));

drop policy if exists membership_delete on public.tenant_memberships;
create policy membership_delete on public.tenant_memberships
  for delete to authenticated
  using (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = tenant_memberships.tenant_id
      and m.user_id = auth.uid()
      and m.role = 'owner'
  ));

do $$
declare
  table_name text;
  table_names text[] := array[
    'customers', 'purifier_units', 'technicians', 'service_jobs', 'amc_contracts',
    'inventory_spares', 'inventory_transactions', 'ro_catalog', 'invoices',
    'whatsapp_messages', 'notification_rules', 'service_readings', 'sms_messages'
  ];
begin
  foreach table_name in array table_names loop
    execute format('alter table public.%I enable row level security', table_name);
    execute format('drop policy if exists tenant_read on public.%I', table_name);
    execute format(
      'create policy tenant_read on public.%I for select to authenticated using (exists (
        select 1 from public.tenant_memberships m
        where m.tenant_id = %I.tenant_id and m.user_id = auth.uid()
      ))',
      table_name, table_name
    );

    if table_name = 'service_jobs' then
      execute format('drop policy if exists tenant_insert on public.%I', table_name);
      execute format(
        'create policy tenant_insert on public.%I for insert to authenticated with check (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'')
        ))',
        table_name, table_name
      );
      execute format('drop policy if exists tenant_update on public.%I', table_name);
      execute format(
        'create policy tenant_update on public.%I for update to authenticated using (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'', ''technician'')
        )) with check (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'', ''technician'')
        ))',
        table_name, table_name, table_name
      );
      execute format('drop policy if exists tenant_delete on public.%I', table_name);
      execute format(
        'create policy tenant_delete on public.%I for delete to authenticated using (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'')
        ))',
        table_name, table_name
      );
    elsif table_name = 'invoices' then
      execute format('drop policy if exists tenant_write on public.%I', table_name);
      execute format(
        'create policy tenant_write on public.%I for all to authenticated using (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'', ''accountant'')
        )) with check (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'', ''accountant'')
        ))',
        table_name, table_name, table_name
      );
    elsif table_name = 'service_readings' then
      execute format('drop policy if exists tenant_write on public.%I', table_name);
      execute format(
        'create policy tenant_write on public.%I for all to authenticated using (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'', ''technician'')
        )) with check (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'', ''technician'')
        ))',
        table_name, table_name, table_name
      );
    else
      execute format('drop policy if exists tenant_write on public.%I', table_name);
      execute format(
        'create policy tenant_write on public.%I for all to authenticated using (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'')
        )) with check (exists (
          select 1 from public.tenant_memberships m
          where m.tenant_id = %I.tenant_id
            and m.user_id = auth.uid()
            and m.role in (''owner'', ''admin'', ''manager'')
        ))',
        table_name, table_name, table_name
      );
    end if;

    execute format('grant select, insert, update, delete on public.%I to authenticated', table_name);
  end loop;
end
$$;

alter table public.workspace_menu_items enable row level security;
drop policy if exists workspace_menu_read on public.workspace_menu_items;
create policy workspace_menu_read on public.workspace_menu_items
  for select to authenticated
  using (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = workspace_menu_items.tenant_id
      and m.user_id = auth.uid()
      and m.role = any(workspace_menu_items.visible_roles)
  ));
drop policy if exists workspace_menu_manage on public.workspace_menu_items;
create policy workspace_menu_manage on public.workspace_menu_items
  for all to authenticated
  using (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = workspace_menu_items.tenant_id
      and m.user_id = auth.uid()
      and m.role in ('owner', 'admin')
  ))
  with check (exists (
    select 1 from public.tenant_memberships m
    where m.tenant_id = workspace_menu_items.tenant_id
      and m.user_id = auth.uid()
      and m.role in ('owner', 'admin')
  ));
grant select, insert, update, delete on public.workspace_menu_items to authenticated;

grant select, insert, update, delete on public.sms_messages to authenticated;

revoke insert on public.tenants, public.tenant_memberships from anon, authenticated;
revoke all on function public.create_tenant(text, text, text) from public, anon;
grant execute on function public.create_tenant(text, text, text) to authenticated;

grant select, update, delete on public.tenants to authenticated;
grant select, update, delete on public.tenant_memberships to authenticated;

create extension if not exists pg_cron;

create schema if not exists audit;
revoke all on schema audit from public, anon, authenticated;

create table if not exists audit.row_change_log (
  id bigint generated always as identity primary key,
  transaction_id bigint not null,
  occurred_at timestamptz not null default clock_timestamp(),
  actor_id uuid,
  tenant_id uuid,
  table_schema text not null,
  table_name text not null,
  operation text not null check (operation in ('INSERT', 'UPDATE', 'DELETE')),
  record_id text not null,
  changed_fields text[] not null default '{}'
);
alter table audit.row_change_log enable row level security;

create index if not exists row_change_log_occurred_at_idx
  on audit.row_change_log (occurred_at desc);
create index if not exists row_change_log_tenant_occurred_at_idx
  on audit.row_change_log (tenant_id, occurred_at desc);
create index if not exists row_change_log_transaction_id_idx
  on audit.row_change_log (transaction_id);

create or replace function audit.log_row_change()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, audit
as $$
declare
  old_row jsonb;
  new_row jsonb;
  logged_row jsonb;
  row_tenant_id uuid;
  row_record_id text;
  fields_changed text[];
begin
  if tg_op = 'INSERT' then
    new_row := to_jsonb(new);
    logged_row := new_row;
    select coalesce(array_agg(field.key order by field.key), array[]::text[])
      into fields_changed
      from jsonb_object_keys(new_row) as field(key);
  elsif tg_op = 'UPDATE' then
    old_row := to_jsonb(old);
    new_row := to_jsonb(new);
    logged_row := new_row;
    select coalesce(array_agg(field.key order by field.key), array[]::text[])
      into fields_changed
      from jsonb_each(new_row) as field(key, value)
      where old_row -> field.key is distinct from field.value;
  else
    old_row := to_jsonb(old);
    logged_row := old_row;
    select coalesce(array_agg(field.key order by field.key), array[]::text[])
      into fields_changed
      from jsonb_object_keys(old_row) as field(key);
  end if;

  if tg_table_name = 'tenants' then
    row_tenant_id := nullif(logged_row ->> 'id', '')::uuid;
  else
    row_tenant_id := nullif(logged_row ->> 'tenant_id', '')::uuid;
  end if;

  row_record_id := coalesce(
    logged_row ->> 'id',
    case
      when logged_row ? 'user_id' then concat_ws(':', logged_row ->> 'tenant_id', logged_row ->> 'user_id')
      when logged_row ? 'view_key' then concat_ws(':', logged_row ->> 'tenant_id', logged_row ->> 'view_key')
      else logged_row ->> 'tenant_id'
    end
  );

  insert into audit.row_change_log (
    transaction_id,
    actor_id,
    tenant_id,
    table_schema,
    table_name,
    operation,
    record_id,
    changed_fields
  )
  values (
    txid_current(),
    auth.uid(),
    row_tenant_id,
    tg_table_schema,
    tg_table_name,
    tg_op,
    row_record_id,
    fields_changed
  );

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

create or replace function audit.purge_expired_row_changes()
returns void
language plpgsql
security definer
set search_path = pg_catalog, audit
as $$
begin
  delete from audit.row_change_log
  where occurred_at < now() - interval '90 days';
end;
$$;

revoke all on function audit.log_row_change() from public, anon, authenticated;
revoke all on function audit.purge_expired_row_changes() from public, anon, authenticated;

do $$
declare
  table_name text;
  existing_job record;
begin
  foreach table_name in array array[
    'tenants',
    'tenant_memberships',
    'customers',
    'purifier_units',
    'technicians',
    'service_jobs',
    'amc_contracts',
    'inventory_spares',
    'inventory_transactions',
    'ro_catalog',
    'invoices',
    'whatsapp_messages',
    'notification_rules',
    'service_readings',
    'sms_messages',
    'workspace_menu_items'
  ]
  loop
    execute format('drop trigger if exists audit_row_change on public.%I', table_name);
    execute format(
      'create trigger audit_row_change after insert or update or delete on public.%I for each row execute function audit.log_row_change()',
      table_name
    );
  end loop;

  for existing_job in
    select jobid from cron.job where jobname = 'audit-row-change-retention'
  loop
    perform cron.unschedule(existing_job.jobid);
  end loop;

  perform cron.schedule(
    'audit-row-change-retention',
    '17 3 * * *',
    'select audit.purge_expired_row_changes();'
  );
end;
$$;
