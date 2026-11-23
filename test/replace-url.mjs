// Réenregistrement d'un site : la nouvelle adresse de connexion remplace l'ancienne si elle reste sur
// le domaine du site (cas Solocal du 23/11/2026 : www.solocal.com/connexion → manager.solocal.com).
import assert from "node:assert/strict";
import { replacedLoginUrl } from "../src/login.js";

const solocal = { domain: "solocal.com", loginUrl: "https://www.solocal.com/connexion" };
assert.equal(replacedLoginUrl(solocal, "https://manager.solocal.com/"), "https://manager.solocal.com/", "sous-domaine du même domaine : remplacée");
assert.equal(replacedLoginUrl(solocal, "https://solocal.com/login"), "https://solocal.com/login", "domaine exact : remplacée");
assert.equal(replacedLoginUrl(solocal, "https://solocal.com.evil.example/"), solocal.loginUrl, "autre domaine : ancienne gardée");
assert.equal(replacedLoginUrl(solocal, "https://notsolocal.com/"), solocal.loginUrl, "suffixe sans point : ancienne gardée");
assert.equal(replacedLoginUrl(solocal, "pas une adresse"), solocal.loginUrl, "adresse illisible : ancienne gardée");
assert.equal(replacedLoginUrl(undefined, "https://exemple.fr/login"), "https://exemple.fr/login", "site nouveau : adresse donnée");
assert.equal(replacedLoginUrl({ domain: "exemple.fr" }, "https://autre.fr/"), "https://autre.fr/", "site sans adresse : adresse donnée");
console.log("replace-url : ok");
