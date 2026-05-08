# Instalador interativo de DNS com BIND9

Este projeto monta um servidor DNS baseado em BIND9, inspirado no guia do Remontti sobre DNS recursivo/autoritativo com Debian, DNSSEC, RPZ, Fail2ban, nftables e monitoramento: <https://blog.remontti.com.br/5958>.

O foco aqui e entregar um instalador interativo, facil de auditar e adaptavel para provedores, empresas e laboratorios.

## O que o instalador faz

- Instala `bind9`, `bind9-utils`, `dnsutils`, `fail2ban`, `nftables` e utilitarios basicos.
- Configura DNS recursivo/cache com ACL de redes autorizadas.
- Aplica perfil autoritativo-only com recursao desativada.
- Cria zonas autoritativas simples com A e AAAA.
- Cria zonas reversas IPv4 com registros PTR.
- Cria zonas reversas IPv6 em `ip6.arpa`.
- Cria zona RPZ para bloqueio de dominios.
- Aplica ajustes de limites do systemd e sysctl.
- Configura Fail2ban para eventos suspeitos do BIND.
- Configura nftables liberando DNS TCP/UDP 53 e SSH.
- Adiciona parametros simples para Zabbix Agent, caso ele ja esteja instalado.
- Faz backup dos arquivos alterados em `/root/dns-installer-backups`.

## Sistemas operacionais recomendados

Recomendado para producao:

- Debian 12 minimal, 64 bits
- Kernel atualizado da distribuicao
- Instalacao limpa, sem painel de hospedagem no mesmo servidor
- BIND9 vindo do repositorio oficial do sistema

Tambem pode funcionar com:

- Debian 11
- Ubuntu Server 22.04 LTS
- Ubuntu Server 24.04 LTS

Para DNS critico, prefira Debian 12 por estabilidade, previsibilidade de pacotes e menor superficie de mudanca.

## Dependencias

O instalador usa pacotes de sistema:

```bash
bind9 bind9-utils bind9-dnsutils dnsutils
curl ca-certificates lsb-release python3
fail2ban nftables logrotate
```

Comandos usados para validacao e operacao:

```bash
named-checkconf
named-checkzone
rndc
dig
systemctl
nft
```

## Como usar

Execute em um servidor Debian/Ubuntu limpo:

```bash
sudo bash install-dns.sh
```

Opcionalmente, torne executavel:

```bash
chmod +x install-dns.sh
sudo ./install-dns.sh
```

Escolha a opcao `1) Instalacao completa guiada` para passar por todas as etapas.

Depois valide:

```bash
dig @127.0.0.1 google.com
systemctl status named
```

Em algumas distribuicoes o servico pode aparecer como `bind9` em vez de `named`.

## Modos de uso

### DNS recursivo/cache

Use quando clientes da sua rede vao consultar este servidor para resolver qualquer dominio da internet.

Recomendacoes:

- Nunca deixe recursao aberta para a internet.
- Configure `allow-recursion` apenas com suas redes IPv4 e IPv6.
- Em servidor recursivo puro, use `allow-query` apenas para redes autorizadas.
- Para IPv6, use `listen-on-v6 { any; };` ou informe o IPv6 local do servidor.
- Inclua seus prefixes IPv6 na ACL, por exemplo `2001:db8:abcd::/48;`.
- Cadastre enderecos/VIPs do proprio resolvedor em `deny-answer-addresses` para reduzir risco de referrals maliciosos apontando para loopback ou para o proprio servidor.
- Use `fetches-per-server` e `fetches-per-zone` abaixo de `recursive-clients` para limitar consultas iterativas simultaneas contra o mesmo servidor/zona.
- Mantenha `dnssec-validation auto;`.
- Use `edns-udp-size 1232;` e `max-udp-size 1232;`, garantindo tambem TCP/53 liberado.
- Use pelo menos dois servidores DNS recursivos independentes.
- Monitore latencia, uso de memoria, queries por segundo e erros SERVFAIL.

### DNS autoritativo

Use quando o servidor vai responder oficialmente por zonas suas, como `seudominio.com.br`.

Recomendacoes:

- Separe recursivo e autoritativo em servidores diferentes quando houver volume alto.
- Em servidor autoritativo publico, aplique o perfil autoritativo-only: `recursion no;`, `allow-query-cache { none; };` e `allow-recursion { none; };`.
- Use pelo menos dois servidores autoritativos em redes ou datacenters diferentes.
- Configure transferencias de zona apenas para secundarios confiaveis.
- Para IPv6, publique registros `AAAA` para hosts que realmente respondem em IPv6.
- Libere DNS em UDP/53 e TCP/53; respostas grandes, DNSSEC e fallback de EDNS dependem de TCP.
- Mantenha `allow-transfer { none; };` como padrao e libere AXFR apenas para secundarios conhecidos.
- Habilite DNSSEC apenas quando tiver rotina clara de chaves, rollover e monitoramento.

### DNS reverso IPv4

Use quando um bloco IPv4 seu foi delegado para seus nameservers e voce precisa responder PTR, por exemplo para e-mail, provedores, clientes corporativos e reputacao de IP.

Exemplo:

- Bloco: `192.0.2.0/24`
- Zona reversa: `2.0.192.in-addr.arpa`
- IP `192.0.2.10`
- Registro PTR dentro da zona: `10 IN PTR host-192-0-2-10.clientes.example.com.`

Recomendacoes:

- So configure reverso publico quando a operadora ou RIR delegou o bloco para seus NS.
- Para blocos menores que `/24`, confirme com a operadora o formato de delegacao usado, pois pode envolver CNAME/RFC 2317.
- Mantenha PTR e A/AAAA coerentes quando o IP for usado para e-mail.
- Em provedores, padronize nomes de PTR por cliente, cidade, POP ou finalidade.

### DNS reverso IPv6

Use quando um prefixo IPv6 foi delegado para seus nameservers. O reverso IPv6 usa a arvore `ip6.arpa`, com cada digito hexadecimal do endereco expandido virando um label em ordem reversa.

Exemplo:

- Prefixo: `2001:db8:abcd::/48`
- Zona reversa: `d.c.b.a.8.b.d.0.1.0.0.2.ip6.arpa`
- IP: `2001:db8:abcd::10`
- PTR dentro da zona: `0.1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0 IN PTR host-10.example.com.`

Recomendacoes:

- Prefira prefixos em fronteira de nibble, ou seja, multiplos de 4 bits: `/32`, `/36`, `/40`, `/44`, `/48`, `/52`, `/56`, `/60`, `/64`.
- Para prefixos fora dessa fronteira, combine a delegacao com o provedor ou RIR antes de automatizar.
- Nao tente gerar PTR para uma faixa IPv6 inteira; cadastre apenas enderecos usados.
- Para e-mail em IPv6, mantenha `AAAA`, PTR, SPF, DKIM, DMARC e HELO coerentes.

### RPZ

Use RPZ para bloquear dominios maliciosos, phishing, malware ou listas internas.

Recomendacoes:

- Comece com uma zona pequena e controlada.
- Teste antes de importar listas grandes.
- Documente quem pode adicionar bloqueios.

## Recomendacoes de hardware

As estimativas abaixo consideram Linux minimal, BIND9 local, cache recursivo e trafego normal. Para picos altos, ataques, muitos logs ou DNSSEC intenso, suba um nivel.

| Perfil | Clientes aproximados | CPU | RAM | Disco | Rede |
|---|---:|---:|---:|---:|---:|
| Laboratorio/pequena rede | ate 200 | 2 vCPU | 2 GB | 20 GB SSD | 100 Mbps |
| Pequena empresa/condominio | 200 a 2.000 | 2 a 4 vCPU | 4 GB | 40 GB SSD | 1 Gbps |
| ISP pequeno | 2.000 a 10.000 | 4 vCPU | 8 GB | 80 GB SSD/NVMe | 1 Gbps |
| ISP medio | 10.000 a 50.000 | 8 vCPU | 16 GB | 120 GB NVMe | 1 a 10 Gbps |
| ISP grande | 50.000 a 200.000 | 16 vCPU | 32 GB | 200 GB NVMe | 10 Gbps |
| Alta escala | acima de 200.000 | cluster | 64 GB+ por no | NVMe | 10 Gbps+ |

Para qualquer quantidade de clientes, a melhor pratica nao e crescer um unico servidor indefinidamente. Use varios resolvedores em paralelo, com Anycast ou balanceamento de rede, e monitore cada no.

## Perfis recomendados

### Recursivo puro

Use para atender clientes internos, assinantes ou redes autorizadas.

O instalador configura:

- `recursion yes;`
- `allow-recursion { redes-confiaveis; };`
- `allow-query-cache { redes-confiaveis; };`
- `allow-query { redes-confiaveis; };`, exceto quando voce informar que tambem respondera zonas autoritativas publicas no mesmo servidor.
- `deny-answer-addresses` para loopback/VIPs do proprio resolvedor.
- `fetches-per-server` e `fetches-per-zone`.
- `edns-udp-size 1232;` e `max-udp-size 1232;`.

### Autoritativo-only

Use para publicar zonas diretas, reversas IPv4 e reversas IPv6 para a internet.

O instalador configura:

- `recursion no;`
- `allow-query { any; };`
- `allow-query-cache { none; };`
- `allow-recursion { none; };`
- `allow-transfer { none; };`
- RRL basico com `rate-limit`.
- `edns-udp-size 1232;` e `max-udp-size 1232;`.

### Misto

O modo misto existe para laboratorio, redes pequenas ou transicao. Em producao, prefira separar recursivo e autoritativo em servidores ou views diferentes.

## Ajustes recomendados por porte

### Ate 2.000 clientes

- `max-cache-size`: 512m a 1024m
- `recursive-clients`: 5000 a 10000
- 2 servidores DNS
- Logs padrao do sistema

### 2.000 a 50.000 clientes

- `max-cache-size`: 1024m a 4096m
- `recursive-clients`: 20000 a 50000
- 2 a 4 servidores DNS
- Monitoramento com Zabbix/Prometheus
- Separar autoritativo do recursivo
- Coletar estatisticas com `rndc stats`

### Acima de 50.000 clientes

- `max-cache-size`: 4096m a 16384m, conforme RAM
- `recursive-clients`: 50000+
- Anycast ou distribuicao por regioes
- Logs amostrados ou enviados para pipeline externo
- Protecao DDoS upstream
- Testes de carga antes de mudancas
- Planejamento separado para IPv4 e IPv6

## Boas praticas de seguranca

- Nao exponha recursao para `any`.
- Mantenha TCP/UDP 53 liberado somente quando o servidor precisar receber consultas externas.
- Restrinja SSH por IP sempre que possivel.
- Atualize o sistema regularmente.
- Use Fail2ban como camada auxiliar, nao como unica protecao.
- Monitore aumento de NXDOMAIN, SERVFAIL, timeout e queries negadas.
- Tenha backups dos arquivos em `/etc/bind`.

## Arquivos importantes

- `/etc/bind/named.conf.options`: opcoes principais do BIND.
- `/etc/bind/named.conf.local`: zonas locais.
- `/etc/bind/zones/`: zonas criadas pelo instalador.
- `/etc/bind/zones/db.*.in-addr.arpa`: zonas reversas IPv4 criadas pelo instalador.
- `/etc/bind/zones/db.*.ip6.arpa`: zonas reversas IPv6 criadas pelo instalador.
- `/etc/sysctl.d/99-dns-installer.conf`: ajustes de kernel.
- `/etc/systemd/system/named.service.d/override.conf`: limite de arquivos abertos.
- `/etc/fail2ban/jail.d/bind-dns-installer.local`: jail do Fail2ban.
- `/etc/nftables.conf`: regras de firewall.

## Testes uteis

Consulta recursiva local:

```bash
dig @127.0.0.1 google.com
```

Consulta usando IP do servidor:

```bash
dig @IP_DO_SERVIDOR google.com
```

Validar configuracao:

```bash
named-checkconf
```

Validar zona:

```bash
named-checkzone seudominio.com.br /etc/bind/zones/db.seudominio.com.br
```

Validar zona reversa:

```bash
named-checkzone 2.0.192.in-addr.arpa /etc/bind/zones/db.2.0.192.in-addr.arpa
```

Testar PTR:

```bash
dig @127.0.0.1 -x 192.0.2.10
```

Validar zona reversa IPv6:

```bash
named-checkzone d.c.b.a.8.b.d.0.1.0.0.2.ip6.arpa /etc/bind/zones/db.d.c.b.a.8.b.d.0.1.0.0.2.ip6.arpa
```

Testar PTR IPv6:

```bash
dig @127.0.0.1 -x 2001:db8:abcd::10
```

Ver estatisticas:

```bash
rndc stats
```

## Observacoes importantes

Antes de aplicar em producao, revise:

- Redes autorizadas para recursao.
- IPs publicos e privados do servidor.
- Politica de firewall.
- Necessidade de IPv6.
- Se o servidor sera recursivo, autoritativo ou ambos.
- Estrategia de redundancia.

O instalador faz backup antes de sobrescrever arquivos, mas nao substitui uma janela de manutencao e um plano de rollback.

## Referencias tecnicas

- ISC, BIND Best Practices - Recursive: <https://kb.isc.org/docs/bind-best-practices-recursive>
- ISC, BIND Best Practices - Authoritative: <https://kb.isc.org/docs/bind-best-practices-authoritative>
- BIND 9 ARM, Configuration Reference: <https://bind9.readthedocs.io/en/v9.18.14/reference.html>
- BIND 9 ARM, IPv6 Support: <https://bind9.readthedocs.io/en/stable/chapter6.html>
- RFC 3596, DNS Extensions to Support IP Version 6: <https://www.rfc-editor.org/rfc/rfc3596>
- DNS Flag Day 2020, EDNS buffer/TCP fallback: <https://www.dnsflagday.net/2020/>
- Debian Wiki, BIND9: <https://wiki.debian.org/BIND9>
- Blog Remontti usado como base do instalador: <https://blog.remontti.com.br/5958>
