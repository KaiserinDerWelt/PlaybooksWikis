[English](README.md) | **Deutsch**

# PlaybooksWikis

Eine Pipeline, die Incident-Response-Playbooks im Markdown-Format als private statische Website auf Azure
App Service veröffentlicht. Zugriff haben nur Mitglieder einer SOC-Gruppe, die sich über Azure Virtual
Desktop verbinden. Phase 1 ergänzt einen Frage-Antwort-Agenten, der Fragen von Analysten anhand der
Playbooks beantwortet und den verwendeten Abschnitt zitiert. Phase 2 (Roadmap) schlägt Playbooks für
Microsoft-Sentinel-Incidents vor.

In diesem Repository gibt es zwei Arten von „Agent“: Der **Pipeline-Agent** ist die selbst gehostete
Azure-Pipelines-Maschine, die das Veröffentlichungsmodul ausführt, und die **Agent-API** ist der
Frage-Antwort-Dienst.

Dieses Repository ist eine Referenzimplementierung. Nichts davon ist bereitgestellt, und aus diesem
Repository läuft keine Pipeline. Die Inhalte unter `samples/` sind fiktiv und dürfen nicht als operative
Handlungsanweisung verwendet werden.

Die verlinkten Detaildokumente (Architektur, Aufgabendefinition, Agent-API, Feature-Pläne) liegen nur auf Englisch vor.

![Zielarchitektur](docs/images/target-architecture.png)

## Inhalt

| Pfad | Beschreibung |
| --- | --- |
| `src/PlaybookSite/` | PowerShell-Modul. Exportiert `Publish-PlaybookSite`, `Invoke-PlaybookRollback`, `Publish-PlaybookAgent` und `ConvertTo-PlaybookSlug`. |
| `tests/PlaybookSite.Tests.ps1` | Pester-5-Testsuite: Unit-Tests für die reinen Funktionen sowie `Integration`-Tests, die die Beispieldaten offline bauen und die Fehlerfälle ausführen. |
| `config/playbooksite.config.json` | Beispielkonfiguration. Azure-Werte sind `${VAR}`-Platzhalter, die aus Umgebungsvariablen aufgelöst werden. |
| `config/negative-*.config.json` | Konfigurationen für die Fehlerfälle in `samples/negative/`. |
| `pipelines/publish-playbooks.yml` | Azure-Pipelines-Definition für die Inhalte: Offline-Validierung bei Pull Requests, Bereitstellung aus `main`. Nur als Referenz. |
| `pipelines/agent-api.yml` | Azure-Pipelines-Definition für die Agent-API: Tests bei Pull Requests, Bereitstellung aus `main`. Wird nur durch Änderungen unter `agent/` ausgelöst. Nur als Referenz. |
| `agent/` | Agent-API: ASP.NET Core auf .NET 10 mit xUnit-Tests. Siehe [agent/README.md](agent/README.md). |
| `samples/playbooks/` | 50 fiktive Playbooks in 10 Kategorien, auf MITRE ATT&CK abgebildet und nach dem Lebenszyklus aus NIST SP 800-61 gegliedert. |
| `samples/eval/` | Evaluierungsdatensatz für den Agenten: 60 Fragen in `golden-questions.jsonl`. |
| `samples/negative/` | Eingaben, die einen Lauf abbrechen müssen: eingeschleuste Secrets und eine Namenskollision. |
| `docs/architecture.md` | Architektur, Pipeline-Stufen, Agent-Design, betriebliche Anforderungen. |
| `docs/task-definition.md` | Anforderungen, Abnahmekriterien, Risiken und Entscheidungsprotokoll. |
| `infra/` | Bicep-Vorlagen für die SOC-Ressourcengruppe und die Netzwerkteile. Siehe [infra/README.md](infra/README.md). |
| `pipelines/infra.yml` | Azure-Pipelines-Definition für die Infrastruktur: Vorlagentests bei Pull Requests, What-if und freigegebene Bereitstellung aus `main`. Nur als Referenz. |
| `tests/Infra.Tests.ps1` | Pester-Tests über die kompilierten Bicep-Vorlagen (Tag `Infra`); ohne Bicep CLI übersprungen. |
| `docs/plans/` | Ein Plan pro Feature, verfasst vor der Umsetzung. |

## Pipeline im Überblick

`Publish-PlaybookSite` führt eine feste Abfolge von Stufen aus. Jede Stufe liefert die Eingabe für die
nächste, und jeder Fehler beendet den Lauf vor der Bereitstellung (Fail-closed). Bei jedem Lauf wird ein
Bericht geschrieben, auch bei fehlgeschlagenen.

| Stufe | Zweck |
| --- | --- |
| F1 Inventory | Quelldateien erfassen und Hashwerte bilden |
| F2 NormalizeNames | Datei- und Ordnernamen auf URL-taugliche Slugs abbilden; Kollisionen ablehnen |
| F3 NormalizeContent | In UTF-8/LF umwandeln, Front Matter prüfen, fehlende H1 ergänzen; Skripte und andere aktive Inhalte ablehnen |
| F4 LinksAndAssets | Relative Links und Bilder auf Website-Pfade umschreiben; nicht auflösbare Ziele ablehnen |
| F5 SecretScan | Musterbasierte Erkennung von Zugangsdaten, Tokens, internen IP-Adressen und Hostnamen |
| F6 Navigation | `mkdocs.yml`, Navigation, Startseite und `web.config` erzeugen |
| F7 Build | `mkdocs build --strict`, Content Security Policy, Inhaltsmanifest, ZIP-Paket |
| F8 Diff | Manifest mit dem Manifest in Produktion vergleichen |
| F9 Preflight | Rein lesende Prüfung der Netzwerk-, Authentifizierungs- und Entra-Zuweisungseinstellungen sowie der Such- und Azure-OpenAI-Dienste, von denen der Agent abhängt |
| F9a Index | Seiten nach Überschriften in Chunks zerlegen, neue oder geänderte Chunks einbetten, den Azure-AI-Search-Index des Releases aufbauen |
| F9b Evaluate | Evaluierungsdatensatz gegen den neuen Index ausführen (und gegen die Agent-API, sobald konfiguriert); bei Unterschreiten eines Schwellenwerts abbrechen |
| F10 Deploy | ZIP-Bereitstellung in den Staging-Slot, Smoke-Test, Slot-Tausch, Smoke-Test in Produktion; Agent-API auf den Index des Releases umstellen; nicht mehr benötigte Release-Indizes löschen |
| F11 Report | `report.json` und `report.md`; enthält niemals Seiteninhalte oder Secret-Werte |

Details zu den Stufen und den Prüfungen von F9 stehen in [docs/architecture.md](docs/architecture.md).

## Voraussetzungen

- PowerShell 7.4 oder neuer
- Pester 5.5 oder neuer
- Python 3 mit den Paketen aus `requirements.txt` (MkDocs 1.6, Material for MkDocs 9.7)
- Node.js 22 oder neuer, nur für die Tests des Chat-Panels (`node --test "tests/chat/*.test.mjs"`)
- Nur für die Stufen F8 bis F10: Az.Accounts und Az.Websites sowie ein angemeldeter Azure-Kontext
- Für F9a: ein Azure-AI-Search-Dienst und ein Azure-OpenAI-Embedding-Deployment, die vom Pipeline-Agenten aus erreichbar sind
- Für die Agent-API: .NET 10 SDK
- Für die Infrastrukturvorlagen und ihre Tests: Bicep CLI

## Verwendung

Tests ausführen:

```powershell
Invoke-Pester ./tests
```

Integrationstests, die einen Website-Build benötigen, werden übersprungen, wenn `python -m mkdocs` nicht
verfügbar ist.

Tests der Agent-API ausführen:

```shell
dotnet test agent/PlaybookAgent.sln
```

Stufen F1 bis F7 lokal ohne Azure-Zugriff ausführen:

```powershell
Import-Module ./src/PlaybookSite/PlaybookSite.psd1
Publish-PlaybookSite -ConfigPath ./config/playbooksite.config.json -Offline
```

Die Ausgabe landet unter `workPath` (`.work/` in der Beispielkonfiguration): die gebaute Website in
`.work/site`, das Paket in `.work/site.zip` und der Bericht in `.work/report`. Der Arbeitsordner wird zu
Beginn jedes Laufs geleert und darf sich nicht mit `sourcePath` überschneiden.

Weitere Ausführungsmodi:

| Befehl | Verhalten |
| --- | --- |
| `Publish-PlaybookSite -ConfigPath <path> -WhatIf` | Führt F1 bis F8 aus und meldet, was bereitgestellt würde |
| `Publish-PlaybookSite -ConfigPath <path> -StopAfter <stage>` | Hält nach der angegebenen Stufe an |
| `Publish-PlaybookSite -ConfigPath <path>` | Vollständiger Lauf einschließlich Indexierung und Evaluierung; überspringt diese und die Bereitstellung, wenn Inhalt und Indexeinstellungen mit der Produktion übereinstimmen |
| `Publish-PlaybookSite -ConfigPath <path> -Force` | Vollständiger Lauf; stellt auch bei unverändertem Inhalt bereit |
| `Invoke-PlaybookRollback -ConfigPath <path>` | Tauscht den Staging-Slot (vorheriges Release) zurück in die Produktion und stellt die Agent-API wieder auf den Index dieses Releases um |
| `Publish-PlaybookAgent -ConfigPath <path> -PackagePath <zip>` | Stellt ein Paket der Agent-API im Staging-Slot des Agenten bereit, prüft die Erreichbarkeit und tauscht es in die Produktion |

`-ReportPath` überschreibt den Speicherort des Berichts. Die Funktion gibt ein Objekt mit `Result`,
`ContentHash`, `Errors`, `Warnings` und `ReportPath` zurück; `Result` ist einer der Werte
`ValidatedOffline`, `WhatIf`, `NoChanges`, `Deployed`, `StoppedAfter<Stage>` oder `Failed`.

## Konfiguration

Relative Pfade in der Konfigurationsdatei werden relativ zum Ordner der Datei aufgelöst. Zeichenketten
der Form `${NAME}` werden durch den Wert der Umgebungsvariablen `NAME` ersetzt. Nicht aufgelöste
Platzhalter sind bei Offline-Läufen zulässig; die Azure-Stufen starten nicht, solange noch welche
vorhanden sind.

| Variable | Verwendung |
| --- | --- |
| `AZURE_SUBSCRIPTION_ID` | Abonnement, in dem die Website gehostet wird |
| `AZURE_TENANT_ID` | Entra-Mandanten-ID |
| `AZURE_RESOURCE_GROUP` | Ressourcengruppe der Web-App |
| `PLAYBOOK_SITE_APP_NAME` | Name der App-Service-App |
| `PLAYBOOK_SITE_AUTH_CLIENT_ID` | Client-ID der Entra-App-Registrierung, die die App-Service-Authentifizierung verwendet |
| `PLAYBOOK_SOC_GROUP_OBJECT_ID` | Objekt-ID der einzigen Gruppe, die für diese App zugelassen ist |
| `PLAYBOOK_SEARCH_ENDPOINT` | Azure-AI-Search-Endpunkt, `https://<service>.search.windows.net` |
| `PLAYBOOK_OPENAI_ENDPOINT` | Azure-OpenAI-Endpunkt (Central US, geprüft gegen `openai.location`), `https://<resource>.openai.azure.com` |
| `PLAYBOOK_EMBEDDING_DEPLOYMENT` | Name des Embedding-Modell-Deployments |
| `PLAYBOOK_AGENT_APP_NAME` | Name der App-Service-App der Agent-API (siehe Abschnitt `agent` unten) |

`AZURE_CLIENT_ID` wird für die App der App-Service-Authentifizierung nicht verwendet, weil die
Azure-Identity-Bibliotheken diese Variable als Identität des aufrufenden Prozesses interpretieren.

Der Abschnitt `evaluation` legt den Pfad zum Evaluierungsdatensatz, den Endpunkt der Agent-API (leer, bis
die Agent-API bereitgestellt ist), die Token-Zielgruppe für Aufrufe des Agenten (`api://<client id>` der
Entra-App der Website) sowie die Schwellenwerte für das Gate fest.

Der Abschnitt `agent` legt die App der Agent-API und ihren Staging-Slot fest, wie lange F10 darauf wartet,
dass der Agent den neuen Index meldet (`healthTimeoutSeconds`), und welche Frage aus dem
Evaluierungsdatensatz F10 zur Bestätigung der Umstellung stellt (`smokeQuestionId`). Solange die
Agent-API nicht bereitgestellt ist, `appName` auf eine leere Zeichenkette setzen: F10 überspringt die
Umstellung dann mit einer Warnung. Ist `PLAYBOOK_AGENT_APP_NAME` nicht gesetzt, brechen Läufe mit
Azure-Zugriff ab, wie bei jedem anderen Platzhalter.

Pipeline-Läufe dürfen sich nicht überschneiden: Auf der Umgebung `soc-playbooks-prod` eine exklusive
Sperre (Exclusive Lock) einrichten, damit die Bereinigung keinen Index löscht, den ein anderer Lauf noch
evaluiert.

Der Abschnitt `chat` schaltet das Chat-Panel ein (`enabled`, Standard: false) und legt die URL des Agenten
fest, die der Browser aufruft (`agentEndpoint`, Standard: `evaluation.agentEndpoint`). Das Panel
ausgeschaltet lassen, bis das Token- und CORS-Verhalten in einer Testumgebung bestätigt ist; siehe
[docs/architecture.md §4.10](docs/architecture.md#410-chat-panel).

Funde des Secret-Scans lassen sich einzeln unterdrücken, indem ihr Fingerabdruck (im Bericht angegeben)
in `secretScan.allowlist` eingetragen wird, nachdem eine Prüfung einen Fehlalarm bestätigt hat.

## Status

| Element | Stand |
| --- | --- |
| Modul, Stufen F1 bis F11 | Implementiert; noch nicht gegen Azure ausgeführt |
| Pester-Tests | Implementiert; 106 Tests erfolgreich |
| Agent-API | Implementiert; 33 xUnit-Tests erfolgreich; noch nicht bereitgestellt |
| Pipeline der Agent-API (`agent-api.yml`) | Verfasst (nur als Referenz) |
| Indexwechsel des Agenten und Bereinigung alter Indizes (F10) | Implementiert; noch nicht gegen Azure ausgeführt |
| Chat-Panel der Website | Umgesetzt, mit 9 Node-Tests; ausgeschaltet, bis seine Authentifizierung in einer Testumgebung bestätigt ist |
| Architektur und Aufgabendefinition | Verfasst |
| Beispiel-Playbooks (50) und Evaluierungsdatensatz (60 Fragen) | Abgeschlossen; die Beispieldaten bauen offline fehlerfrei |
| Suchindexierung (F9a) | Implementiert; noch nicht gegen Azure ausgeführt |
| Evaluierungs-Gate (F9b) | Implementiert; prüft nur die Retrieval-Qualität, bis `evaluation.agentEndpoint` gesetzt ist; noch nicht gegen Azure ausgeführt |
| Bicep-Vorlagen für die Ressourcengruppe | Verfasst, mit Pipeline und 10 Vorlagentests; noch nicht bereitgestellt |
| Microsoft-Sentinel-Triage (Phase 2) | Nicht begonnen |

## Sicherheit

Keine echten Playbooks, Mandanten- oder Abonnement-IDs und keine Zugangsdaten committen. GitHub Secret
Scanning und Push Protection aktiviert lassen. Die Testdaten für den Secret-Scanner verwenden erfundene
Werte.

## Lizenz

Es wurde keine Lizenz erteilt. Alle Rechte vorbehalten.
