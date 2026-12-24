# `update_all` queries: `set`/`inc` over literals, pins, expressions and fragments, repeated
# and piped `update` clauses, and updates filtered through a join or a subquery. The probe
# runs each in a transaction it rolls back (`Mutare.Ecto.SemanticHarness.observation/3`).
[
  "from u in User, where: u.age > 18, update: [set: [score: 0]]",
  "from u in User, where: u.age > 18, update: [set: [score: u.score + 1, name: \"x\"], inc: [age: 1]]",
  "from u in User, where: u.age > 18, update: [inc: [age: -1, score: 2]]",
  "from u in User, where: u.age > 18, update: [set: [score: ^5, active: ^false]]",
  "from u in User, where: u.age > 18, update: [set: [score: coalesce(u.score, 0) * 2]]",
  "from u in User, where: u.age > 18, update: [set: [score: fragment(\"? + ?\", u.score, 1)]]",
  "from u in User, where: u.age > 18, update: [set: [active: u.age > 30]]",
  "from u in User, where: u.age > 18, update: [set: [active: true, name: nil]]",
  "from u in User, where: u.age > 18, update: [set: [status: :inactive]]",
  "from u in User, where: u.age > 18, update: [set: ^[score: 0]]",
  "from u in User, where: u.age > 18, update: [set: [{^:score, 0}]]",
  "from u in User, where: u.age > 18, update: [set: [score: 0]], update: [inc: [age: 1]]",
  "User |> where([u], u.age > 18) |> update([u], set: [score: u.score * 2]) |> update(inc: [age: 1])",
  "User |> where([u], u.age > 18) |> update(set: [score: 0])",
  "User |> update([u], set: [score: ^(1 + 1)]) |> where([u], u.id == 1 or u.age > ^60)",
  "from u in User, join: p in Post, on: p.user_id == u.id and p.views > 10, update: [set: [score: p.views]]",
  "from u in User, where: u.id in subquery(from p in Post, where: p.views > 10, select: p.user_id), update: [set: [score: 0]]",
  "from u in User, where: u.age > 18, update: [set: [score: 0]], select: u.id",
  "from u in User, update: [set: [score: 0]], where: u.score - 1 >= 99 and u.rating / 2.0 < 3.0"
]
