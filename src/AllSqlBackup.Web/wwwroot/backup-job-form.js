"use strict";

const form = document.getElementById("backup-job-form");
const engine = form.elements.namedItem("Form.Engine");
const destination = form.elements.namedItem("Form.DestinationKind");
const staging = form.querySelector("[data-sql-staging]");
const windowsAuth = form.querySelector("[data-windows-auth]");
const integrated = windowsAuth.querySelector("input");
const dbCredentials = form.querySelectorAll("[data-db-credentials]");
const dbPasswordHint = form.querySelector("[data-db-password-hint]");
const destinationCredentials = form.querySelectorAll("[data-destination-credentials]");
const legacyFtp = form.querySelector("[data-legacy-ftp]");
const shareHelp = form.querySelector("[data-share-only]");
const path = form.elements.namedItem("Form.DestinationPath");
const pathLabel = form.querySelector("[data-destination-path-label]");

function toggleField(group, visible) {
    group.hidden = !visible;
    group.querySelector("input").disabled = !visible;
}

function updateEngine() {
    const isSqlServer = engine.value === "sqlserver";
    const usesPassword = !(isSqlServer && integrated.checked);
    toggleField(staging, isSqlServer);
    toggleField(windowsAuth, isSqlServer);
    dbCredentials.forEach(group => toggleField(group, usesPassword));
    dbPasswordHint.hidden = !usesPassword;
}

function updateDestination() {
    const isFtp = destination.value === "ftp";
    const isShare = destination.value === "share";
    destinationCredentials.forEach(group => toggleField(group, isFtp || isShare));
    toggleField(legacyFtp, isFtp);
    shareHelp.hidden = !isShare;
    if (isShare) {
        path.setAttribute("aria-describedby", shareHelp.id);
    } else {
        path.removeAttribute("aria-describedby");
    }
    pathLabel.textContent = isFtp ? "Server address" : isShare ? "Network share path" : "Folder path";
}

engine.addEventListener("change", updateEngine);
integrated.addEventListener("change", updateEngine);
destination.addEventListener("change", updateDestination);
updateEngine();
updateDestination();
