# Como atualizar o bot no servidor (guia para quem não é desenvolvedor)

O código fica no GitHub, mas o bot roda no servidor da Oracle. Quando uma correção é
aprovada no GitHub (o "merge"), **ela ainda não está valendo no bot**: alguém precisa
levá-la até o servidor. Estes dois comandos fazem isso com segurança.

| Quero... | Comando (dentro da pasta do projeto, no servidor) |
|---|---|
| Colocar no ar a versão nova | `./scripts/atualizar.sh` |
| Desfazer a última atualização | `./scripts/voltar.sh` |

## Primeira vez (uma única vez)

1. Entre no servidor pelo SSH (ou pelo console da Oracle) e vá até a pasta do projeto.
2. Baixe os scripts: `git pull`. Se o git reclamar de qualquer coisa, **pare e chame um desenvolvedor**.
3. Rode `pm2 status`. Devem existir os processos **`bomman-backend`** e **`bomman-gateway`**.
   Se os nomes forem outros, use-os assim (troque pelos nomes reais):
   `PM2_BACKEND=nome1 PM2_GATEWAY=nome2 ./scripts/atualizar.sh`

## No dia a dia: `./scripts/atualizar.sh`

O script mostra **o que vai mudar** e pergunta se pode continuar. Depois faz, nesta ordem:

1. **Confere** se há novidade no GitHub (se não há, não faz nada).
2. **Backup** das duas bases (`data/sessions.db`: conversas; `whatsapp_auth.db`: login do WhatsApp).
   Fica em `backups/` (guarda os 10 mais recentes).
3. **Baixa** o código novo (e as dependências, se mudaram).
4. **Reinicia** o bot (alguns segundos sem responder; mensagens recebidas nesse intervalo
   normalmente chegam quando reconectar).
5. **Confere** se o bot subiu. **Se não subir, ele volta sozinho para a versão anterior.**
6. **Reconecta o WhatsApp.** Isso é necessário: o gateway não reabre a conexão sozinho
   depois de reiniciar.

Dica: faça fora do horário de pico e fique alguns minutos olhando o WhatsApp da empresa.

## Se algo der errado: `./scripts/voltar.sh`

- `./scripts/voltar.sh`: volta só o **código**. As conversas feitas depois da atualização
  são mantidas.
- `./scripts/voltar.sh --com-dados`: volta também os bancos ao estado de antes da
  atualização. **Conversas feitas depois dela são perdidas** (por isso ele pede confirmação).
- Depois de voltar, rodar `atualizar.sh` de novo **reaplica** a versão que foi desfeita.
  Só faça isso depois de a correção ter sido feita no GitHub.

## Quando chamar um desenvolvedor

Chame (e envie a saída completa do comando) se o script disser:

- "alterações que não estão no GitHub" ou "arquivos de código alterados direto no servidor";
- "ATUALIZAÇÃO REVERTIDA" (a versão nova não subiu; o bot voltou sozinho para a anterior);
- "sobrescreveria o arquivo vivo" (voltar apagaria dados do servidor, então ele se recusa);
- "O WhatsApp está pedindo QR Code" (o login do WhatsApp foi perdido; não é culpa da atualização).

## O que estes scripts NÃO fazem

- Não instalam nem configuram o servidor (para isso existe o `install.sh`).
- Não atualizam o dashboard (Streamlit), só `bomman-backend` e `bomman-gateway`.
- Não corrigem a segurança do repositório (credenciais e dados de clientes versionados).
  Quando essa limpeza for feita, o `atualizar.sh` já sabe lidar com ela: para o bot por
  alguns segundos e mantém os bancos do servidor.
