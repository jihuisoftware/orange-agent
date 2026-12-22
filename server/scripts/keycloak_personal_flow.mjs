// Only the private, task-owned Keycloak realm. Capture its normal redirect
// in this temporary test profile and let the API test deliver the callback.
import {createRequire} from "node:module";
import {join} from "node:path";
import {readFileSync} from "node:fs";

const issuer = "http://127.0.0.1:44180";
const site = "https://127.0.0.1:43122";
let raw = "";
for await (const chunk of process.stdin) raw += chunk;
const {authorization, fixture, tools} = JSON.parse(raw);
const destination = new URL(authorization);
if (destination.origin !== issuer ||
    destination.pathname !== "/realms/orange-dev/protocol/openid-connect/auth" ||
    destination.searchParams.get("client_id") !== "orange-user" ||
    destination.searchParams.get("redirect_uri") !== site+"/api/v1/auth/callback") {
  throw new Error("Not a personal development flow");
}
const require = createRequire(import.meta.url);
const {chromium} = require(join(tools,"package"));
let step="launch";
const stage=value=>{step=value;process.stderr.write("STAGE "+step+"\n");};
stage("launch");
const browser = await chromium.launch({channel:"chrome",headless:true});
try {
  const context=await browser.newContext({serviceWorkers:"block"});
  const page=await context.newPage();
  page.setDefaultTimeout(16000);
  let deliver;
  const callback=new Promise(resolve=>{deliver=resolve;});
  page.on("request", req=>{
    const target=new URL(req.url());
    if(target.origin===site && target.pathname==="/api/v1/auth/callback" && req.isNavigationRequest() && req.method()==="GET"){
      deliver(target.pathname+target.search);
    }
  });
  await context.route("**/*",async route=>{
    const target=new URL(route.request().url());
    if(target.origin===issuer && (target.pathname.startsWith("/realms/orange-dev/")||
        target.pathname.startsWith("/resources/")))return route.continue();
    if(target.origin===site && target.pathname==="/api/v1/auth/callback" &&
       route.request().isNavigationRequest() && route.request().method()==="GET"){
      deliver(target.pathname+target.search);
    }
    await route.abort();
  });
  stage("authorization");
  await page.goto(authorization,{waitUntil:"domcontentloaded"});
  stage("form");
  const form=new URL(await page.locator("#kc-form-login").getAttribute("action"));
  if(form.origin!==issuer || form.pathname!=="/realms/orange-dev/login-actions/authenticate"){
    throw new Error("Wrong login form");
  }
  const user=JSON.parse(readFileSync(fixture,"utf8")).users[0];
  stage("login");
  await page.locator("#username").fill(user.username);
  await page.locator("#password").fill(user.password);
  stage("submit");
  await page.locator("#kc-login").click({noWaitAfter:true});
  stage("callback");
  try {
    const path=await Promise.race([callback,new Promise((_,reject)=>{
      setTimeout(()=>reject(new Error("Login redirect missing")),17000).unref();
    })]);
    process.stdout.write(path);
  } finally {stage("complete");}
} finally {
  await browser.close();
}
