# Huismus

Een lichte kern voor je huis, gebouwd in Elixir. Versie 0.1 leest en bedient een
Itho Daalderop-ventilatie via de NRG.Watch-add-on. Zie [PLAN.md](PLAN.md).

Nu werkt stap 1: een MQTT-broker die elk bericht van de add-on logt.

## Starten

Installeer [mise](https://mise.jdx.dev) en zet een gebruikersnaam en wachtwoord in `.env`:

```sh
MQTT_USERNAME=itho
MQTT_PASSWORD=kies-een-wachtwoord
```

Daarna:

```sh
mise run setup
mise run start
```

De broker luistert op poort 1883; `MQTT_PORT` verandert dat. Alle berichten komen ook in
`captures/itho.log`. Dat bestand en `.env` blijven buiten git.

De verbinding is niet versleuteld. Gebruik de broker alleen op je thuisnetwerk.

## De add-on verbinden

1. Noteer de huidige MQTT-instellingen van de add-on, zodat je terug kunt.
2. Vul het IP-adres van deze computer in, poort 1883 en de gegevens uit `.env`.
3. Laat het basistopic op `itho` staan.

## Ontwikkelen

`mise run check` controleert de opmaak, compileert zonder waarschuwingen en draait de tests.

Commits volgen [Conventional Commits](https://www.conventionalcommits.org) zonder scope:
`feat: ...`, niet `feat(mqtt): ...`. De `commit-msg`-hook controleert dat met Vale.
