# Concluir a edição de vendas

## Acesso escolhido

Manter a opção somente na guia **Vendas** da tela principal, para administradores. Não adicionar a edição à área **Administração**.

O caminho será: sair de Administração pela seta de voltar, abrir **Vendas** e localizar **Editar venda** na coluna **Ações**, à direita da tabela.

## Trabalho pendente

1. Corrigir a leitura dos pagamentos de pedidos antigos. A função atual contém uma referência incorreta no cálculo do troco, que pode impedir a abertura da edição desses pedidos.
2. Verificar a distribuição dos pagamentos entre itens, preservando o total recebido por cada forma de pagamento e evitando diferenças de centavos.
3. Repetir os testes de alteração de código de barras, quantidade, preço, desconto, pagamentos, cliente, vendedor, data, observações e status.
4. Confirmar que as alterações recalculam estoque, custos e totais do pedido numa única operação; uma falha não pode deixar alterações parciais.
5. Verificar que somente administradores ativos podem editar, mantendo o cancelamento disponível aos usuários autorizados.
6. Conferir a tela na guia Vendas, finalizar as verificações e salvar as alterações do trabalho em andamento.

## Critérios de conclusão

- A edição abre e salva sem erros nos casos testados.
- Pagamentos antigos não são duplicados ao editar um item.
- Troca de produto e quantidade ajustam o estoque corretamente.
- Cancelar, reativar e cancelar novamente não duplicam ajustes.
- Correções usam códigos de produtos cadastrados, sem modificar o cadastro do produto.
- Vendedores não recebem a opção de edição.
- A opção permanece somente na guia Vendas.

## Detalhes técnicos

- Corrigir a referência `cash` para `_cash` em `public.get_sale_edit`, por uma nova migração.
- Ampliar os testes reversíveis de `src/test/sale-edit.sql` com pagamentos divididos em centavos e executá-los sem deixar registros de teste.
- Executar os testes de cálculo e verificar a compilação mais recente.
- Conferir a interface com dados simulados quando não houver sessão real disponível; distinguir esse teste da validação autenticada de ponta a ponta.

## Fora deste trabalho

Não alterar o fluxo de novas vendas nem adicionar telas à Administração. A validação anterior de importação em Entradas Compras continua separada e depende de sessão autenticada e da planilha original.
