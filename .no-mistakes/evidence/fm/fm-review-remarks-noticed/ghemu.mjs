// Local GitHub emulator for `gh api`: GraphQL is validated and executed against
// GitHub's published public schema (@octokit/graphql-schema) with graphql-js;
// REST "List reviews for a pull request" is served from the same review data.
// Review data: $GHEMU_DATA/<owner>/<repo>/<number>.json, oldest first:
//   [{id, login, body, state, submitted_at, comments:[{id, in_reply_to}]}]
import fs from 'node:fs';
import { createRequire } from 'node:module';
const require = createRequire(process.env.GHEMU_NPM + '/package.json');
const { buildSchema, graphql } = require('graphql');
const SDL = fs.readFileSync(process.env.GHEMU_NPM + '/node_modules/@octokit/graphql-schema/schema.graphql', "utf8")
  // graphql-js refuses deprecated implementations of undeprecated interface
  // fields, which GitHub serves; drop only the deprecation markers.
  .replace(/@deprecated\(reason:\s*"(?:[^"\\]|\\.)*"\s*\)/g, "").replace(/@deprecated\b/g, "");

const args = process.argv.slice(2);
let host = process.env.GH_HOST || 'github.com', path = null, query = null;
const vars = {};
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--hostname') host = args[++i];
  else if (a === '--jq' || a === '-H' || a === '-q') i++;
  else if (a === '--paginate') {}
  else if (a === '-f' || a === '--raw-field' || a === '-F' || a === '--field') {
    const kv = args[++i]; const k = kv.slice(0, kv.indexOf('=')); let v = kv.slice(kv.indexOf('=') + 1);
    if (a === '-F' || a === '--field') { // gh's typed conversion
      if (v === 'true') v = true; else if (v === 'false') v = false; else if (v === 'null') v = null;
      else if (/^-?\d+$/.test(v)) v = Number(v);
    }
    if (k === 'query') query = v; else vars[k] = v;
  } else if (!a.startsWith('-')) path = a;
}
function fail(msg) { process.stderr.write(msg + '\n'); process.exit(1); }
if (host !== 'github.com') fail(`emulator: no data on host ${host}`);
const load = (owner, repo, number) => {
  const f = `${process.env.GHEMU_DATA}/${owner}/${repo}/${number}.json`;
  return fs.existsSync(f) ? JSON.parse(fs.readFileSync(f, 'utf8')) : null;
};
const window = (list, a, what) => {
  if (a.first == null && a.last == null) throw new Error(`You must provide a \`first\` or \`last\` value to properly paginate the \`${what}\` connection.`);
  for (const k of ['first', 'last']) if (a[k] != null && (a[k] < 0 || a[k] > 100)) throw new Error(`Requesting ${a[k]} records on the \`${what}\` connection exceeds the \`${k}\` limit of 100 records.`);
  let l = list; if (a.first != null) l = l.slice(0, a.first); if (a.last != null) l = l.slice(Math.max(0, l.length - a.last));
  return { totalCount: list.length, nodes: l };
};
if (path === 'graphql') {
  const schema = buildSchema(SDL, { assumeValidSDL: true });
  const root = {
    repository: ({ owner, name }) => ({
      __typename: 'Repository',
      pullRequest: ({ number }) => {
        const reviews = load(owner, name, number);
        if (!reviews) throw new Error(`Could not resolve to a PullRequest with the number of ${number}.`);
        return {
          __typename: 'PullRequest', number,
          reviews: (a) => window(reviews.map((r) => ({
            __typename: 'PullRequestReview', databaseId: r.id, body: r.body ?? '', state: r.state,
            submittedAt: r.state === 'PENDING' ? null : r.submitted_at,
            author: r.login == null ? null : { __typename: 'User', login: r.login },
            comments: (c) => window((r.comments || []).map((cm) => ({
              __typename: 'PullRequestReviewComment', databaseId: cm.id,
              replyTo: cm.in_reply_to == null ? null : { __typename: 'PullRequestReviewComment', databaseId: cm.in_reply_to },
            })), c, 'comments'),
          })), a, 'reviews'),
        };
      },
    }),
  };
  const res = await graphql({ schema, source: query, variableValues: vars, rootValue: root });
  if (res.errors && res.errors.length) fail('GraphQL: ' + res.errors.map((e) => e.message).join('; '));
  process.stdout.write(JSON.stringify(res) + '\n');
} else {
  const m = /^repos\/([^/]+)\/([^/]+)\/pulls\/(\d+)\/reviews(\?.*)?$/.exec(path || '');
  if (!m) fail(`emulator: no REST route for ${path}`);
  const reviews = load(m[1], m[2], Number(m[3]));
  if (!reviews) fail('HTTP 404: Not Found');
  process.stdout.write(JSON.stringify(reviews.map((r) => {
    const o = { id: r.id, user: r.login == null ? null : { login: r.login }, body: r.body ?? '', state: r.state };
    if (r.state !== 'PENDING') o.submitted_at = r.submitted_at;
    return o;
  })) + '\n');
}
