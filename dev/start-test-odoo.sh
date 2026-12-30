#!/bin/zsh
# Zeiterfassung für Odoo – Test-Odoo starten
# Copyright (C) 2026 Baumgärtner Marketing GmbH
# SPDX-License-Identifier: AGPL-3.0-or-later
#
#   dev/start-test-odoo.sh       Odoo 19 auf http://localhost:8079
#   dev/start-test-odoo.sh 20    Odoo 20 auf http://localhost:8078
#   dev/start-test-odoo.sh 18    Odoo 18 auf http://localhost:8077
#   dev/start-test-odoo.sh 17    Odoo 17 auf http://localhost:8076
#
# Startet Odoo mit Demodaten (nur dieser Rechner), installiert Zeiterfassung, Anwesenheiten und
# Verkauf und legt API-Schlüssel für diese Testbenutzer an:
#
#   admin           Administrator, darf stempeln
#   mitarbeiter     Mitarbeiter nur mit Grundrechten; die App zeigt die Anwesenheit nur an
#   sachbearbeiter  genehmigt die Anwesenheiten von „mitarbeiter“ und hat dadurch „Sachbearbeiter:
#                   Anwesenheiten verwalten“, ist aber nicht sein eigener Anwesenheitsgenehmiger.
#                   Das Recht scheint da, Odoo lehnt sein eigenes Stempeln aber ab.
#   zweifirmen      hat Mitarbeiter in zwei Firmen („YourCompany“ und „Testfirma Foto“); dazu gibt es
#                   ein Projekt der zweiten Firma („Fotoprojekt“) und eines für alle Firmen.
#   selbst          darf seine eigenen Anwesenheiten anlegen und ändern, aber nicht löschen (ein
#                   Recht, das es erst ab Odoo 20 gibt)
#
# Alle haben am 15.01.2026 einen abgerechneten Zeiteintrag.
#
# Die Schlüssel stehen danach in dev/.env, bei den anderen Versionen in dev/.env-<Version> (nicht im
# Repository). Erneut aufrufen legt neue Schlüssel an.
# Aufräumen: docker compose -p zeiterfassung-test down -v (andere Versionen: zeiterfassung-test-<Version>)

set -euo pipefail
cd "${0:A:h}"
VERSION=${1:-19}
ENV_FILE=.env-$VERSION
export COMPOSE_PROJECT_NAME=zeiterfassung-test-$VERSION
case $VERSION in
  17) export ODOO_PORT=8076 ;;
  18) export ODOO_PORT=8077 ;;
  19) export ODOO_PORT=8079 COMPOSE_PROJECT_NAME=zeiterfassung-test; ENV_FILE=.env ;;
  20) export ODOO_PORT=8078 ;;
  *) echo "Version 17, 18, 19 oder 20 angeben." >&2; exit 1 ;;
esac
export ODOO_VERSION=$VERSION.0
DB=zeiterfassung

docker compose up -d db
until docker compose exec -T db pg_isready -U odoo >/dev/null 2>&1; do sleep 1; done

installed() {
  docker compose exec -T db psql -U odoo -d "$DB" -tAc \
    "SELECT 1 FROM ir_module_module WHERE name = 'sale_timesheet' AND state = 'installed'" 2>/dev/null | grep -q 1
}
if ! installed; then
  echo "Richte die Datenbank $DB mit Demodaten ein (dauert einige Minuten) …"
  # Odoo 17 und 18 laden Demodaten von selbst.
  DEMO=()
  (( VERSION >= 19 )) && DEMO=(--with-demo)
  docker compose run --rm -T odoo odoo -d "$DB" -i hr_timesheet,hr_attendance,sale_timesheet "${DEMO[@]}" \
    --load-language=de_DE --stop-after-init >/dev/null
fi

docker compose up -d odoo

docker compose run --rm -T odoo odoo shell -d "$DB" --no-http --log-level=warn <<'PY' | grep -E '^(ADMIN|EMPLOYEE|OFFICER|MULTI|SELF)_' > "$ENV_FILE.new"
from datetime import datetime, timedelta
from odoo import Command
# Bis Odoo 18 heißt das Feld für die Rechte eines Benutzers `groups_id`.
groups = 'group_ids' if 'group_ids' in env['res.users']._fields else 'groups_id'
admin = env.ref('base.user_admin')
admin.write({'lang': 'de_DE', 'tz': 'Europe/Berlin'})

# Mitarbeiter nur mit Grundrechten: interne Benutzerin plus „Zeiterfassung: eigene Einträge“.
employee_user = env['res.users'].search([('login', '=', 'mitarbeiter')], limit=1)
if not employee_user:
    employee_user = env['res.users'].with_context(no_reset_password=True).create({
        'name': 'Erika Mustermann',
        'login': 'mitarbeiter',
        'lang': 'de_DE',
        'tz': 'Europe/Berlin',
        groups: [(6, 0, [env.ref('base.group_user').id, env.ref('hr_timesheet.group_hr_timesheet_user').id])],
    })
    env['hr.employee'].create({'name': 'Erika Mustermann', 'user_id': employee_user.id})

# Sachbearbeiter: Genehmiger für Erika. Odoo gibt ihm dafür selbst das Recht „Sachbearbeiter:
# Anwesenheiten verwalten“; für die eigenen Anwesenheiten ist niemand eingetragen.
officer_user = env['res.users'].search([('login', '=', 'sachbearbeiter')], limit=1)
if not officer_user:
    officer_user = env['res.users'].with_context(no_reset_password=True).create({
        'name': 'Max Beispiel',
        'login': 'sachbearbeiter',
        'lang': 'de_DE',
        'tz': 'Europe/Berlin',
        groups: [(6, 0, [env.ref('base.group_user').id, env.ref('hr_timesheet.group_hr_timesheet_user').id])],
    })
    env['hr.employee'].create({'name': 'Max Beispiel', 'user_id': officer_user.id})
    employee_user.employee_id.attendance_manager_id = officer_user

# Zwei Firmen: Zora hat in jeder einen Mitarbeiter. Odoo bucht ihre Einträge in der Firma des Projekts.
main_company = env.ref('base.main_company')
second_company = env['res.company'].search([('name', '=', 'Testfirma Foto')], limit=1) \
    or env['res.company'].create({'name': 'Testfirma Foto'})
multi_user = env['res.users'].search([('login', '=', 'zweifirmen')], limit=1)
if not multi_user:
    multi_user = env['res.users'].with_context(no_reset_password=True).create({
        'name': 'Zora Zweifirmen',
        'login': 'zweifirmen',
        'lang': 'de_DE',
        'tz': 'Europe/Berlin',
        'company_id': main_company.id,
        'company_ids': [Command.set([main_company.id, second_company.id])],
        groups: [Command.set([env.ref('base.group_user').id, env.ref('hr_timesheet.group_hr_timesheet_user').id])],
    })
for company in (main_company, second_company):
    if not env['hr.employee'].search([('user_id', '=', multi_user.id), ('company_id', '=', company.id)]):
        env['hr.employee'].with_company(company).create(
            {'name': 'Zora Zweifirmen', 'user_id': multi_user.id, 'company_id': company.id})
if not env['project.project'].search([('name', '=', 'Fotoprojekt')]):
    env['project.project'].with_company(second_company).create(
        {'name': 'Fotoprojekt', 'company_id': second_company.id, 'allow_timesheets': True})
shared_project = env['project.project'].search([('name', '=', 'Gemeinsames Projekt')], limit=1) \
    or env['project.project'].create({'name': 'Gemeinsames Projekt', 'company_id': False, 'allow_timesheets': True})
if not shared_project.task_ids:
    env['project.task'].create({'name': 'Testaufgabe', 'project_id': shared_project.id})

# Eigene Anwesenheiten bearbeiten: ein Recht ab Odoo 20.
own_group = env.ref('hr_attendance.group_hr_attendance_own', raise_if_not_found=False)
self_user = env['res.users'].search([('login', '=', 'selbst')], limit=1)
if own_group and not self_user:
    self_user = env['res.users'].with_context(no_reset_password=True).create({
        'name': 'Sven Selbst',
        'login': 'selbst',
        'lang': 'de_DE',
        'tz': 'Europe/Berlin',
        groups: [Command.set([own_group.id, env.ref('hr_timesheet.group_hr_timesheet_user').id])],
    })
    env['hr.employee'].create({'name': 'Sven Selbst', 'user_id': self_user.id})

# Abgerechnete Zeiteinträge: Leistung nach Aufwand in einem Auftrag, die Rechnung dazu ist gebucht.
lines = env['account.analytic.line']
missing = [user for user in admin | employee_user | officer_user | multi_user | self_user
           if not lines.search([('name', '=', 'Abgerechnet (Test)'), ('user_id', '=', user.id)], limit=1)]
if missing:
    service = {'detailed_type': 'service'} if 'detailed_type' in env['product.template']._fields else {'type': 'service'}
    product = env['product.product'].create({
        'name': 'Beratung nach Aufwand (Test)', 'list_price': 100, 'invoice_policy': 'delivery',
        'service_type': 'timesheet', **service})
    partner = env['res.partner'].create({'name': 'Muster GmbH (Test)'})
    order = env['sale.order'].create({
        'partner_id': partner.id,
        'order_line': [Command.create({'product_id': product.id, 'product_uom_qty': 10})]})
    order.action_confirm()
    project = env['project.project'].create({
        'name': 'Website-Betreuung (Test)', 'allow_billable': True, 'allow_timesheets': True,
        'partner_id': partner.id, 'sale_line_id': order.order_line.id})
    for user in missing:
        lines.create({
            'name': 'Abgerechnet (Test)', 'project_id': project.id, 'unit_amount': 1.5, 'date': '2026-01-15',
            'employee_id': user.employee_id.id})
    order._create_invoices().action_post()

def api_key(user):
    keys = env['res.users.apikeys'].with_user(user).sudo()
    name = 'Zeiterfassung für Odoo (Test)'
    # Odoo 17 kennt kein Ablaufdatum.
    if env['res.users.apikeys']._fields.get('expiration_date'):
        return keys._generate('rpc', name, datetime.now() + timedelta(days=30))
    return keys._generate('rpc', name)

admin_key = api_key(admin)
employee_key = api_key(employee_user)
officer_key = api_key(officer_user)
multi_key = api_key(multi_user)
if own_group:
    print(f"SELF_KEY={api_key(self_user)}")
    print(f"SELF_LOGIN={self_user.login}")
env.cr.commit()
print(f"ADMIN_KEY={admin_key}")
print(f"ADMIN_LOGIN={admin.login}")
print(f"EMPLOYEE_KEY={employee_key}")
print(f"EMPLOYEE_LOGIN={employee_user.login}")
print(f"OFFICER_KEY={officer_key}")
print(f"OFFICER_LOGIN={officer_user.login}")
print(f"MULTI_KEY={multi_key}")
print(f"MULTI_LOGIN={multi_user.login}")
PY

{
  echo "URL=http://localhost:$ODOO_PORT"
  echo "DB=$DB"
  cat "$ENV_FILE.new"
} > "$ENV_FILE"
rm -f "$ENV_FILE.new"
chmod 600 "$ENV_FILE"
echo "Test-Odoo $VERSION läuft auf http://localhost:$ODOO_PORT (Datenbank $DB). Schlüssel in dev/$ENV_FILE."
