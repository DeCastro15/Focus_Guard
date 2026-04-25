# Focus Guard

App para Windows que ajuda a manter foco bloqueando sites e aplicativos durante uma sessao.

## Como rodar

1. Abra `ABRIR_FOCUS_GUARD.bat` ou `run_focus_guard.bat`.
2. A versao principal roda em PowerShell/WPF, entao nao precisa instalar Python.
3. Para bloqueio forte de sites, use o botao `Windows admin` dentro do app ou rode `run_focus_guard_as_admin.ps1`.

## Como usar

- Em `Sites`, adicione dominios como `youtube.com`, `instagram.com` ou `twitter.com`.
- Em `Apps`, adicione nomes de processos como `discord.exe`, `steam.exe`, `whatsapp.exe` ou apenas `discord`.
- Use `So no foco` para fechar o app apenas durante uma sessao de foco.
- Use `Sempre bloqueado` para manter o app fechado fora dos dias marcados em `Liberar em`.
- Use `Datas extras` para liberar uma data especifica no formato `AAAA-MM-DD`.
- Regras permanentes pedem a senha do app para salvar, editar ou remover.
- A aba `Manual` explica o que cada parte faz dentro do app.
- O switch `Escuro` alterna entre modo claro e escuro; o app lembra sua escolha.
- Defina os minutos da sessao e clique em `Iniciar foco`.
- A aba `Tempo` mostra quanto tempo o computador ficou com cada aplicativo ou janela em primeiro plano enquanto o app estava aberto.

## Observacoes importantes

- O bloqueio de sites edita o arquivo do Windows `hosts`, entao exige administrador.
- Sem administrador, o app ainda salva regras e tenta um bloqueio leve redirecionando sites proibidos quando detecta a URL no navegador.
- Sites proibidos sao redirecionados para `https://aluno.gamaprevest.com/` quando detectados no navegador.
- O bloqueio por `hosts` cobre o dominio listado e a variacao `www.`. Subdominios como `m.youtube.com` precisam ser adicionados separadamente se escaparem.
- O bloqueio de apps fecha processos pelo nome. Evite adicionar processos essenciais do Windows.
- Exemplo: para liberar `discord.exe` aos fins de semana, escolha `Sempre bloqueado` e marque `Sab` e `Dom`.
- O historico fica salvo em `focus_guard_config.json` na mesma pasta do app.
