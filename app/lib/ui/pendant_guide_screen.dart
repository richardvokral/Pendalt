import 'package:flutter/material.dart';

/// A short guide to the Limitless Pendant itself: the button, the LED, power,
/// restart, factory reset and charging, and what this app does differently.
///
/// In Czech (the person using it reads Czech; the rest of the UI is English).
/// Written only from sources, never guessed: Limitless's own help center
/// (offline since the service ended; read through search-result quotes),
/// memsist.com's field manual written from it, and Omi's help pages for the
/// Limitless Pendant. Where they disagree, the text says so.
class PendantGuideScreen extends StatelessWidget {
  const PendantGuideScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget h(String s) => Padding(
          padding: const EdgeInsets.only(top: 20, bottom: 6),
          child: Text(s, style: text.titleMedium),
        );
    Widget p(String s) => Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(s, style: text.bodyMedium),
        );
    Widget note(String s) => Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(s, style: text.bodySmall?.copyWith(fontStyle: FontStyle.italic)),
        );

    return Scaffold(
      appBar: AppBar(title: const Text('Návod k pendantu')),
      body: SelectionArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            note('Sepsáno z nápovědy Limitless (po skončení služby už offline) a z návodů, které z ní vycházejí '
                '(Memsist, nápověda Omi). Kde se zdroje liší, je to uvedeno. Co platí s touto aplikací, je '
                'označeno „V této aplikaci“.'),
            h('Tlačítko'),
            p('Pendant má jediné tlačítko, na boku.'),
            const _Item(
              title: 'Krátký stisk',
              body: 'Označí okamžik („hvězdička“: v aplikaci Limitless tím šlo označit důležitou chvíli '
                  'rozhovoru). Dioda krátce blikne (podle jedné recenze žlutě).\n'
                  'V této aplikaci: když je pendant připojený, stisk se zachytí a uloží jako značka; je vidět '
                  'v záložce Pendant na řádku Button. Zatím se ověřuje, jestli pendant stisky opravdu posílá. '
                  'Stisky ve chvíli, kdy pendant připojený není, aplikace nevidí.',
            ),
            const _Item(
              title: 'Podržení asi 2 sekundy',
              body: 'Zapnutí a vypnutí. Zdroje se tu liší: Memsist píše, že 2 s zapínají a vypínají pendant '
                  '(nahrávání se pak spustí samo), jiné návody a Omi, že dlouhý stisk spouští a zastavuje '
                  'nahrávání. V obou případech po vypnutí nenahrává.',
            ),
            const _Item(
              title: 'Stisk a hned podržení',
              body: 'Začátek továrního resetu (viz níže). Pozor, smaže nestažené nahrávky.',
            ),
            const _Item(
              title: 'Podržení 10 a více sekund',
              body: 'Zruší svítící červenou (režim obnovy), když pendant není na nabíječce.',
            ),
            h('Dioda'),
            const _Led(colors: [Colors.white], title: 'Bílá svítí', body: 'Nahrává. Svítí proto, aby okolí '
                'vědělo, že pendant nahrává. Jde jen ztlumit (to uměla aplikace Limitless), ne vypnout.'),
            const _Led(colors: [Colors.white, Colors.orange], title: 'Bílá střídavě s oranžovou',
                body: 'Nahrává a zároveň se nabíjí.'),
            const _Led(colors: [Colors.orange], title: 'Oranžová', body: 'Nabíjí se.'),
            const _Led(colors: [Colors.green], title: 'Zelená', body: 'Nabito. Při prvním připojení do '
                'nabíječky (probuzení z přepravního režimu) znamená „v pořádku“.'),
            const _Led(colors: [Colors.blue], title: 'Modrá', body: 'Připraven ke spárování, s telefonem '
                'spárovaný není (třeba po továrním resetu).'),
            const _Led(colors: [Colors.purple], title: 'Fialová', body: 'Probíhá tovární reset.'),
            const _Led(colors: [Colors.red], title: 'Červená svítí', body: 'Režim obnovy (recovery). '
                'Ukončení: drž tlačítko, dokud nezhasne (mimo nabíječku 10 a více sekund).'),
            const SizedBox(height: 4),
            p('Červené blikání hlásí chybu:'),
            const _Led(colors: [Colors.red], title: '3× bliknutí, 2 s pauza, stále dokola',
                body: 'Nahrávání se nemohlo znovu spustit (po restartu nebo dlouhém stisku): pendant potřebuje '
                    'srovnat hodiny s telefonem.\nV této aplikaci: připoj ho. Aplikace mu při každém připojení '
                    'pošle čas.'),
            const _Led(colors: [Colors.red], title: '10× bliknutí, 1 s pauza, opakuje',
                body: 'Plná paměť.\nV této aplikaci: připoj ho se zapnutým Auto-offload. Aplikace stáhne, co v '
                    'telefonu ještě není, a pak uvolní paměť.'),
            const _Led(colors: [Colors.red], title: '4× bliknutí, 5 s pauza, stále dokola',
                body: 'Teplota mimo povolený rozsah. Nech pendant vychladnout nebo ohřát.'),
            const _Led(colors: [Colors.red], title: 'Pomalu „dýchá“ červeně',
                body: 'Nepodařilo se spustit mikrofony. Pomůže restart.'),
            const _Led(colors: [Colors.red], title: 'Velmi rychlé blikání bez pauz',
                body: 'Chyba při startu. Pomůže restart.'),
            h('Zapnutí a vypnutí'),
            p('Zapnutí: podrž tlačítko asi 2 s. Když nereaguje (je vybitý nebo ještě v přepravním režimu), '
                'nejdřív ho připoj do nabíječky a pak znovu podrž 2 s. Nahrávání se spustí samo a rozsvítí '
                'se bílá.'),
            p('Vypnutí: podrž tlačítko asi 2 s (viz rozdíl mezi zdroji u tlačítka).'),
            h('Restart'),
            p('Když bliká chyba nebo pendant nereaguje:\n'
                '1. Drž tlačítko, dokud dioda nezčervená, a pusť.\n'
                '2. Drž tlačítko znovu, dokud dioda nezhasne.'),
            p('Aplikace Limitless uměla restart i z telefonu. Tato aplikace to zatím neumí: příkaz k restartu '
                'v protokolu neznáme.'),
            p('Mazání nahrávek uvádí nápověda jen u továrního resetu, ne u restartu. Kdyby po restartu '
                'blikala červená 3× s pauzou, připoj pendant k aplikaci (srovná hodiny).'),
            h('Tovární reset (jen v nouzi)'),
            p('Pozor: smaže nahrávky, které ještě nejsou v telefonu, a zruší spárování s telefonem. Předtím '
                'nech aplikaci všechno stáhnout (záložka Pendant: Backlog „idle“, žádná karta o zaseknutých '
                'stránkách).'),
            p('1. Odpoj ho z nabíječky. Svítí-li červená, drž tlačítko 10 a více sekund, dokud nezhasne.\n'
                '2. Stiskni a pusť, a hned stiskni a drž.\n'
                '3. Drž, dokud se neobjeví fialová. Pusť, až fialová zhasne.\n'
                '4. Modrá znamená, že reset proběhl a pendant čeká na spárování.\n'
                '5. Svítí-li místo toho červená, druhý stisk přišel pozdě: začni znovu od kroku 1.'),
            p('V této aplikaci pak: záložka Pendant → ⋮ → Forget pendant, potom Scan → Connect. Pokud se '
                'nespojí, zruš ještě spárování „Pendant“ v nastavení Bluetooth v Androidu a zkus to znovu.'),
            h('Nabíjení'),
            p('Nabíjí se přes USB-C a nahrávat může i při nabíjení. Oranžová znamená, že se nabíjí, zelená '
                'nabito; při nahrávání během nabíjení se střídá bílá s oranžovou. Stav baterie v procentech '
                'ukazuje záložka Pendant (Battery), když je připojený.'),
            h('Co dělá tato aplikace jinak'),
            p('• Paměť pendantu uvolní, jen když je zvuk prokazatelně v telefonu (Auto-offload). Stránky, '
                'které pendant nikdy nepošle, smaže jen po tvém potvrzení (karta v záložce Pendant).\n'
                '• Krátké stisky tlačítka ukládá jako značky. Později je pošle na server, aby z nich shrnutí '
                'poznalo důležitý okamžik (třeba úkol).'),
            h('Zdroje'),
            note('help.limitless.ai: původní nápověda (barvy diody, tovární reset), dnes offline\n'
                'memsist.com/limitless/pendant: návod sepsaný z oficiální nápovědy\n'
                'help.omi.me: FAQ k pendantu Limitless s Omi (tovární reset)\n'
                'github.com/BasedHardware/omi: kód Omi (události tlačítka)'),
          ],
        ),
      ),
    );
  }
}

class _Item extends StatelessWidget {
  final String title;
  final String body;
  const _Item({required this.title, required this.body});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: text.titleSmall),
          Text(body, style: text.bodyMedium),
        ],
      ),
    );
  }
}

/// One LED state: its colour dots (two for alternating), what it means.
class _Led extends StatelessWidget {
  final List<Color> colors;
  final String title;
  final String body;
  const _Led({required this.colors, required this.title, required this.body});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final outline = Theme.of(context).colorScheme.outline;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 40,
            child: Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Row(
                children: [
                  for (final c in colors)
                    Container(
                      width: 14,
                      height: 14,
                      margin: const EdgeInsets.only(right: 4),
                      decoration: BoxDecoration(color: c, shape: BoxShape.circle, border: Border.all(color: outline)),
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: text.titleSmall),
                Text(body, style: text.bodyMedium),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
