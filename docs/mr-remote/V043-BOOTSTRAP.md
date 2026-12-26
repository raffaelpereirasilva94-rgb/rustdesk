# MRDesk - primeira instalacao Stable (candidato de laboratorio)

## Diagnostico e escopo

Em MRDESK-LIMPO, uma instalacao somente com o MSI oficial 0.4.3 terminou
com servico Running/Automatic, mas sem a raiz publica de producao e sem
MRDesk-UpdateGate/admission.lock. O Worker apresentou UnknownError e a
conexao foi recusada pelo estado de seguranca indisponivel. O bloqueio
fail-closed e correto. Nao alterar Core, Flutter, Worker, cliente, protocolo,
chaves, politica de major upgrade ou a release v0.4.3 publicada.

O novo opt-in de empacotamento Stable inclui em MSI Binary o GateTool de
producao ja homologado (SHA-256 8DC2D0B1C891BB2AB17808C37655795E2B2AE48FC4243173B476B4039217B3B6).
A DLL de custom actions recebe apenas a DER publica do certificado do
Worker assinado, com SHA-256 fixo
BB59FB9E670DE2278A78E48A4C4C3E2CCC029F538200AAEDB83FCB3274D87EA4.
O catalogo de 111 arquivos da aplicacao permanece inalterado no candidato
de reaproveitamento 0.4.3. Os streams Binary sao cobertos pela assinatura do MSI;
a auditoria confere seu conteudo e a tabela real de acoes.

## Consentimento e transacao

O MSI autoassinado nao pode demonstrar a propria confiabilidade em um Windows
que ainda nao confia na raiz. Distribuir via TI e conferir previamente o
SHA-256 do MSI por um canal independente e autentico. A importacao nao e
silenciosa: a tela de pasta da instalacao interativa explica que a confianca
abrange toda a maquina e oferece uma caixa de autorizacao inicialmente
desmarcada. UAC continua vigente. A raiz e mais ampla que o pin interno do
atualizador; uma futura migracao para um certificado publicamente confiavel
pode reduzir essa necessidade. Nao distribuir PFX, chave privada ou senha.

- Se o certificado publico exato ja estiver em LocalMachine Root, preservar.
- Sem raiz, exigir consentimento no modo de UI completo; sem consentimento
  (incluindo instalacao silenciosa limpa), falhar antes de iniciar o servico.
- A acao elevada adiciona somente DER pinada, valida data, nao substitui
  certificados existentes e marca a nova entrada com nonce de transacao.
- O rollback remove apenas a entrada exata marcada por aquela transacao;
  nunca remove raiz ja existente. Se o rollback estiver desabilitado,
  a preparacao recusa a operacao.
- O GateTool binario fixo e executado antes do StartServices, com retorno
  obrigatorio de sucesso. Gate existente apenas validado, nunca reparado,
  substituido, renomeado ou apagado. Nenhum lock e relaxado.
- O Gate e um provisionamento persistente, fora do ciclo MSI por projeto.
  Se a instalacao falhar depois de cria-lo, preservar para revalidacao.
  Gate parcial/invalido falha fechado e precisa de analise administrativa;
  nunca remover automaticamente um gate ou marker em rollback/uninstall.
- Certificado previamente autorizado permanece em uninstall/upgrade; a
  politica de remocao/revogacao e responsabilidade do administrador.
  Acoes de bootstrap nao rodam em REMOVE=ALL.

## Fluxo existente

Usar a branch de trabalho deste documento e o pipeline release-stable.ps1.
Plan nao compila. InstallerPreview e uma modalidade de laboratorio do
mesmo pipeline: autentica os checkpoints do commit
6ecc3f9411a54983b4c0a81dbe4f5c3c5f562311, confere hash do MSI publicado
4DE91A5D6874CE8AA571D3B82AA05C4863278311E641CB317BB1596E97555D43,
reutiliza Input/Audit/SignedWorker e so compila WiX e CustomActions.
Compara o catalogo inteiro com o Audit original, recusa avisos divergentes,
e exige ASSINAR MSI PREVIA antes da assinatura. Nao gera manifesto, nao
cria tag/release e nao altera o checkpoint original. O diretorio de saida
InstallerPreview nao e checkpoint Release. O candidato 0.4.3 nao substitui
o MSI oficial nem outro produto da mesma versao.

O futuro Prepare, para versao superior coerente com os binarios, integra
o bootstrap no mesmo packager; Audit e Publish tambem exigem as tabelas e
streams de bootstrap. Nao publicar sem homologacao e autorizacao explicita.
Nao reutilizar 0.4.3 sob um numero de versao superior: os perfis compilados
e MSI devem corresponder. Nenhuma versao nova e definida nesta branch.

## Testes obrigatorios antes de distribuicao

1. Restaurar snapshot Windows limpo isolado (ausencia de MRDesk, raiz
   homologacao/producao, Session Gate, staging e runtime). Conferir hash
   do candidato por canal independente. Somente MSI, sem GateTool externo.
2. Registrar previa visual do assistente: consentimento claro e desmarcado.
3. Instalar interativamente sem consentimento: falha, raiz continua ausente,
   nenhum servico instalado/iniciado, sem gate novo. Preservar log MSI.
4. Restaurar snapshot limpo. Autorizar consentimento, finalizar instalacao,
   auditar versao, raiz LocalMachine, pin SHA-256, Worker Authenticode Valid,
   perfil stable GATE=true, ACL/owner e admission.lock via GateTool aprovado
   apenas como auditoria posterior. Servico Running/Automatic, sem pending.
5. Simular gate invalido preexistente somente em VM descartavel; consentir,
   exigir falha, raiz nova revertida e gate preexistente intacto; nao corrigir
   ACL nem exercer conexao com estado invalido. Preservar logs.
6. Testar instalacao silenciosa sem raiz: recusar. Testar usuario padrao,
   UAC ligado/desligado, cancelamento e rollback em VM. Raiz nao pode ser
   adicionada sem consentimento; nao reduzir protecoes do Windows.
7. Repetir instalacao valida em snapshot limpo e executar testes funcionais
   de conexao, mouse, teclado, clipboard, arquivos, encerramento, reinicio,
   verificacao de atualizacoes. Testar repair e uninstall sem apagar gate.
8. Para futura versao superior, testar upgrade manual e pelo Worker com
   gate/raiz preexistentes, sessao ativa bloqueada e reserva exclusiva
   mantida. Certificado e identidades do gate nao devem sofrer alteracao.
   Teste de atualizacao real nao pode ser simulado por mudar a versao de
   um MSI 0.4.3. Homologacao e Stable continuam separados.

Resultado atual: somente testes estaticos Python de transformacao e auditoria
de tabela com fixtures (nao certificados/executaveis reais). Compilacao MSVC,
WiX, assinatura e comportamento Windows ainda aguardam teste.
