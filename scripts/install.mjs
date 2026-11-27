// Installs an empty database and creates the load-test API key, so a new build's baseline needs no
// clicking through the Admin. Then run scripts/seed.mjs with the printed key, and save the baseline.
//   1. system.installSystem with the SelfHostedAuth admin user (ADMIN_EMAIL, ADMIN_PASSWORD);
//   2. logs in as that user;
//   3. security.createApiKey with cms.*, backgroundTasks.* and `tasks`: the background tasks API
//      checks a permission named `tasks`, which the Admin never grants
//      (findings/02-tasks-api-checks-wrong-permission-name.md).
// Prints the key's token on the last line as `API_KEY=<token>`.
// Runs in the `client` compose service; env: API_URL, ADMIN_EMAIL, ADMIN_PASSWORD.
const API = process.env.API_URL || "http://localhost:3002";

const gql = async (query, variables, token) => {
    const headers = { "content-type": "application/json" };
    if (token) {
        headers.authorization = `Bearer ${token}`;
    }
    const res = await fetch(`${API}/graphql`, { method: "POST", headers, body: JSON.stringify({ query, variables }) });
    const body = await res.json();
    if (!res.ok || body.errors) {
        throw new Error(`${res.status}: ${JSON.stringify(body.errors ?? body)}`);
    }
    return body.data;
};

const email = process.env.ADMIN_EMAIL;
const password = process.env.ADMIN_PASSWORD;
if (!email || !password) {
    throw new Error("set ADMIN_EMAIL and ADMIN_PASSWORD");
}

const installed = await gql(`{ system { isSystemInstalled { data } } }`);
if (installed.system.isSystemInstalled.data) {
    console.log("already installed");
} else {
    const result = await gql(
        `mutation ($input: JSON!) { system { installSystem(installationInput: $input) { data error { message } } } }`,
        { input: [{ app: "SelfHostedAuth", data: { firstName: "Load", lastName: "Test", email, password } }] }
    );
    if (result.system.installSystem.error) {
        throw new Error(`installSystem: ${result.system.installSystem.error.message}`);
    }
    console.log("installed");
}

const login = await gql(
    `mutation ($email: String!, $password: String!) { selfHostedAuthLogin(email: $email, password: $password) { data { token } error { message } } }`,
    { email, password }
);
const token = login.selfHostedAuthLogin.data?.token;
if (!token) {
    throw new Error(`login: ${JSON.stringify(login.selfHostedAuthLogin.error)}`);
}

const created = await gql(
    `mutation ($data: SecurityApiKeyInput!) { security { createApiKey(data: $data) { data { id token } error { message } } } }`,
    {
        data: {
            name: "Load test",
            // Optional in the GraphQL input, but createApiKeyInputSchema requires it, and the
            // error ("expected string, received undefined") doesn't say which field.
            slug: "load-test",
            description: "cms.*, backgroundTasks.*, tasks",
            permissions: [{ name: "cms.*" }, { name: "backgroundTasks.*" }, { name: "tasks" }]
        }
    },
    token
);
const key = created.security.createApiKey;
if (key.error || !key.data?.token) {
    throw new Error(`createApiKey: ${JSON.stringify(key.error ?? key.data)}`);
}
console.log(`API_KEY=${key.data.token}`);
