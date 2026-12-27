-- albedo: fragment
session IN (SELECT id FROM transfer_scope) AND parent IN (SELECT id FROM transfer_scope)
