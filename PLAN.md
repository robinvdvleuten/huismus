# Plan versie 0.1: de Itho uitlezen en bedienen

## Doel

Eén Elixir-app waar de NRG.Watch-add-on rechtstreeks via MQTT mee verbindt. Op een webpagina zie je live meetwaarden en grafieken, en zet je de ventilatie harder of zachter.

**0.1 is klaar als:**

1. De add-on met onze broker verbindt, ook vanzelf opnieuw na een herstart van de app.
2. De pagina de actuele waarden toont, plus een grafiek per gekozen meetwaarde.
3. Laag, middel en hoog werken, en de pagina pas "gelukt" meldt als de Itho de verandering zelf terugmeldt.
4. De pagina duidelijk laat zien wanneer de add-on offline is.
5. Alles als container draait en we het geheugengebruik hebben gemeten.

## Opzet

```
Itho ── add-on ──MQTT──▶ broker (MqttX) ──▶ Itho-proces ──▶ webpagina (LiveView)
                  ◀── itho/cmd ────────────── commando's ◀──┘
```

| Onderdeel | Keuze | Waarom |
|---|---|---|
| Broker | MqttX 0.13, ingebouwd | Actief onderhouden, Apache 2.0. Nipper valt af: één release en de broncode is niet meer te vinden. |
| Toestand | Eén proces met laatste waarden en 24 uur historie in het geheugen | Geen database nodig om het idee te bewijzen. Historie is weg na een herstart. |
| Scherm | Phoenix LiveView, grafiek als eenvoudige SVG | Live updates zonder grafiekbibliotheek. |

## Wat de add-on spreekt

Standaard begint elk topic met `itho`. De statusinterval staat standaard op 10 seconden.

| Topic | Richting | Inhoud |
|---|---|---|
| `itho/ithostatus` | van de Itho | JSON met meetwaarden; de velden verschillen per model |
| `itho/state` | van de Itho | Snelheid 0-255, alleen CVE en HRU ECO 200 |
| `itho/lastcmd` | van de Itho | Laatste commando en waar het vandaan kwam |
| `itho/remotesinfo` | van de Itho | Afstandsbedieningen, soms met CO2 |
| `itho/deviceinfo` | van de Itho | Model en firmware |
| `itho/lwt` | van de Itho | `online` of `offline` |
| `itho/cmd` | naar de Itho | Commando als JSON |

Commando's:

- `{"vremote":"low"}`, `medium` of `high`: voor modellen die afstandsbedieningen ondersteunen. De virtuele afstandsbediening moet eerst aan de Itho gekoppeld zijn.
- `{"speed":150,"timer":15}`: traploos, alleen CVE en HRU ECO 200, en alleen als de Itho op medium of auto staat.

## Stappen

### 1. Verbinden en meekijken
App met broker die elk bericht logt. Verbinden kan alleen met gebruikersnaam en wachtwoord.
**Klaar als:** we echte berichten van jouw Itho zien en een voorbeeld hebben opgeslagen als testdata.
**Beslismoment:** hieruit blijkt het model, welke meetwaarden er zijn en welke commando's kunnen.

### 2. Commando's sturen
Eerst laag, middel en hoog vanaf de opdrachtregel. Een traploze snelheid alleen als jouw model dat kan.
**Klaar als:** de ventilatie hoorbaar verandert en de terugmelding klopt.

### 3. Waarden bewaren
Berichten omzetten naar meetwaarden en 24 uur bewaren. Onbekende velden en kapotte JSON mogen de app niet laten crashen.
**Klaar als:** tests slagen met de opgeslagen berichten en een nagebootste add-on.

### 4. Webpagina
Actuele waarden, grafieken, knoppen en online/offline.
**Klaar als:** een wijziging via de gewone afstandsbediening ook vanzelf op de pagina verschijnt.

### 5. Container
Image bouwen, herstart testen en geheugen meten.
**Klaar als:** de app een dag stabiel draait en we weten of hij op de NAS past.

## Risico's

- **Homebridge kan tijdelijk stoppen.** Loopt jouw huidige plugin via MQTT, dan raakt hij de Itho kwijt zodra de add-on naar onze broker wijst. Noteer vooraf de MQTT-instellingen van de add-on, zodat terugzetten een kwestie van minuten is.
- **Commando's kunnen genegeerd worden** als de virtuele afstandsbediening niet gekoppeld is. Daarom controleren we altijd de terugmelding.
- **Geen versleuteling in 0.1.** Alleen gebruiken op het thuisnetwerk en geen poorten openzetten naar internet.
- **MqttX is nog geen 1.0.** De versie vastzetten en niet ongemerkt bijwerken.

## Niet in 0.1

- **0.2:** één automatisering, op basis van de meetwaarden die stap 1 oplevert.
- **0.3:** Matter via MatterEx, zodat de Itho in Apple Home verschijnt.
- **Later:** Aqara, Tado, historie op schijf, meerdere apparaten.

## Bronnen

- Add-on: https://github.com/arjenhiemstra/ithowifi/wiki/MQTT-integration
- Snelheidsregeling: https://github.com/arjenhiemstra/ithowifi/wiki/Controlling-the-speed-of-a-fan
- MqttX: https://github.com/cignosystems/mqttx
