# Adedonha em família

<img src="icone.png" alt="Ícone do jogo" width="96">

Uma letra, várias categorias, cada um no seu celular. O jogo abre no navegador: não precisa instalar nem criar conta.

**Jogar:** <https://adedonha-site.vercel.app>

## Como jogar

1. Uma pessoa digita o nome e toca em **Criar sala**. Ela é o anfitrião.
2. Toque em **Convidar pelo WhatsApp** ou passe o código da sala, de 5 letras.
3. O anfitrião escolhe as categorias, o tempo e o número de rodadas, e toca em **Começar**.
4. Preencha tudo com a letra sorteada. Dependendo da regra, a rodada acaba no **STOP!**, no fim do tempo ou no que vier primeiro.
5. Confiram as respostas juntos. O anfitrião fecha a conferência e os pontos são somados.

| Resposta | Pontos |
|---|---|
| Válida e única | 10 |
| Igual à de outra pessoa, ou marcada como **Duplicado** | 5 |
| Em branco, com outra letra, só uma letra ou anulada pelo **Duvido** | 0 |

O **Duvido** anula a resposta quando mais da metade dos outros jogadores duvida.

**PIN:** cada jogador recebe um PIN de 6 números na sala. No mesmo celular, a volta é automática. Para voltar por outro aparelho, use o mesmo nome e o PIN.

## Arquivos

| Arquivo | Para que serve |
|---|---|
| `index.html` | O jogo inteiro: tela, estilo e código |
| `config.js` | Endereço e chave pública do Supabase |
| `manifest.json`, `icone.png` | Nome e ícone ao adicionar à tela inicial |
| `logo.svg`, `logo-escuro.svg` | Logo para os temas claro e escuro |
| `supabase/` | Banco de dados: tabelas e funções do jogo |

Não há instalação de pacotes nem build.

## Montar do zero

### 1. Banco

Crie um projeto no [Supabase](https://supabase.com), abra o **SQL Editor** e rode os arquivos de `supabase/`, um por vez, **nesta ordem**:

1. `1-banco.sql`
2. `2-atualiza-banco.sql`
3. `3-atualizacao-banco.sql`
4. `4-corrige-pontos.sql`
5. `5-seguranca.sql`

Os arquivos reescrevem funções uns dos outros. Se rodar um deles de novo, rode também todos os seguintes.

### 2. Configuração

1. No `config.js`, coloque a URL e a chave pública (`sb_publishable_...`) do seu projeto.
2. No começo do `index.html`, na linha `Content-Security-Policy`, troque o endereço do Supabase pelo mesmo do `config.js`. Sem isso, o navegador bloqueia a conexão.

### 3. Publicação

Envie para qualquer hospedagem de site estático: `index.html`, `config.js`, `manifest.json`, `icone.png`, `logo.svg` e `logo-escuro.svg`.

O site oficial está na Vercel, ligado a este repositório: cada envio para `main` publica sozinho.

### Rodar no computador

Na pasta do projeto, com Python instalado:

```
python -m http.server 8000
```

Abra <http://localhost:8000>. O jogo usa o banco configurado no `config.js`.

## Segurança

- A chave do `config.js` é pública e pode aparecer no código. **Nunca** coloque ali a chave `secret` nem a `service_role`.
- Ninguém lê nem grava direto nas tabelas. O site só usa as funções `dd_...`, que conferem quem está chamando.
- Há limite de salas criadas, de entradas e de tentativas de PIN a cada 10 minutos.
- A letra só sai do banco 3 segundos antes de a rodada começar.
- Salas com mais de 3 dias são apagadas quando alguém cria uma sala nova.
