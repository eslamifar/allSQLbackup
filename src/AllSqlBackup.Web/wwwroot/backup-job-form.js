"use strict";

const form = document.getElementById("backup-job-form");
const engine = form.elements.namedItem("Form.Engine");
const destination = form.elements.namedItem("Form.DestinationKind");
const staging = form.querySelector("[data-sql-staging]");
const transferFields = form.querySelectorAll("[data-transfer-only]");
const shareHelp = form.querySelector("[data-share-only]");
const path = form.elements.namedItem("Form.DestinationPath");
const pathLabel = form.querySelector("[data-destination-path-label]");

function toggleField(group, visible) {
    group.hidden = !visible;
    group.querySelector("input").disabled = !visible;
}

function updateEngine() {
    toggleField(staging, engine.value === "sqlserver");
}

function updateDestination() {
    const isFtp = destination.value === "ftp";
    const isShare = destination.value === "share";
    transferFields.forEach(group => toggleField(group, isFtp));
    shareHelp.hidden = !isShare;
    if (isShare) {
        path.setAttribute("aria-describedby", shareHelp.id);
    } else {
        path.removeAttribute("aria-describedby");
    }
    pathLabel.textContent = isFtp ? "Server address" : isShare ? "Network share path" : "Folder path";
}

engine.addEventListener("change", updateEngine);
destination.addEventListener("change", updateDestination);
updateEngine();
updateDestination();
