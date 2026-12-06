# Studio Essencia - Infraestrutura alvo

Esta raiz do repositorio implementa a arquitetura alvo do Studio Essencia em
CloudFormation:

- VPC privada com tres Availability Zones.
- Um unico Elastic IP publico, anunciado pelo gateway ativo.
- Dois gateways EC2 em sub-redes publicas, um ativo e um reserva, executando
  Nginx e NAT.
- Tres managers do Docker Swarm, um por AZ, com IPs privados fixos.
- `N` workers de aplicacao em Auto Scaling Group, sem IP publico.
- MySQL e RabbitMQ em nos dedicados, com volumes EBS proprios; o Redis roda no
  no do RabbitMQ e usa o mesmo volume de dados.
- Bucket S3 de comprovantes e imagens, criado pela stack do cluster e injetado
  no backend. Comprovantes ficam privados; `servicos/` e `usuarios/` tem
  leitura publica para o frontend exibir as imagens.
- Servicos de aplicacao presos a `node.role == worker` e
  `node.labels.role == app`.
- A aplicacao e publicada automaticamente: Compose e bootstrap fonte em
  `scripts/` sao empacotados no template do cluster e o manager 1 roda o
  `docker stack deploy` quando o Swarm fica pronto.
- Data Lake em S3 (Bronze/Silver/Gold), necessario ao deploy do cluster, e
  pipeline ETL diario opcional com Lambda, Glue, Step Functions e Scheduler.

> **Estado do laboratorio (ultimo registro: 2026-10-29):** o ambiente AWS foi
> removido para interromper o consumo. Naquele momento nao havia stacks,
> instancias running, volumes, snapshots nem Elastic IP do projeto. A key pair
> `studio-essencia-key` e o arquivo SSH local foram mantidos porque nao geram
> custo e aceleram o redeploy; o `HostName` do gateway no arquivo SSH foi
> neutralizado para `192.0.2.1` ate o proximo deploy.
>
> **Backup:** as stacks do cluster retem os volumes EBS, mas nao criam
> snapshots. Neste momento nao existe backup do projeto na AWS. Se os dados
> forem necessarios no futuro, crie e teste os snapshots antes de remover os
> volumes.
>
> **Limite do laboratorio:** o AWS Academy permite no maximo **9 instancias
> running**. A configuracao validada usa `N=2` workers: 3 managers + 2 workers +
> 2 nos de dados + 2 gateways = 9 instancias. Com `N=3` seriam 10 e a decima
> seria terminada automaticamente pelo laboratorio. Por isso o template limita
> `WorkerCount` e `WorkerMaxSize` a 2.
>
> **Custo minimo:** os defaults usam `t3.micro` nos gateways e managers,
> `t3.small` nos workers e `t3.medium` nos dois nos de dados. O volume raiz de
> 8 GiB foi testado e **nao e suficiente para o WAHA**: a extracao da imagem
> enche o disco e a task falha. Por isso o default de `RootVolumeSize` e
> **20 GiB**; `DataVolumeSize` tambem e **20 GiB**, para acomodar
> `/data/mysql`, `/data/rabbitmq` e `/data/redis` (AOF do cache). Se o backend
> ou o WAHA sofrerem OOM, aumente apenas `WorkerInstanceType` para `t3.medium`.
>
> **Ultima execucao validada (historico):** Swarm com 3 managers, 2 workers, 2
> nos de dados e 2 gateways; stack da aplicacao com todos os servicos em `1/1`;
> frontend 200, backend 401 (esperado sem credenciais), RabbitMQ, WAHA e
> `/nginx-health` 200; dados do MySQL e das filas do RabbitMQ preservados;
> failover e failback do gateway revalidados. O ambiente foi destruido depois
> dessa validacao; esses resultados nao descrevem recursos ativos.
>
> A stack atualmente descrita tem **8 servicos** (incluindo worker, Redis e Grafana). Este
> README nao consulta a AWS; confirme o estado atual no console.

## Como subir

O fluxo recomendado e criar as stacks nesta ordem:

1. `01-network.yml`
2. `02-gateway.yml`
3. `03-datalake.yml` (crie antes de `04-cluster.yml`; o cluster importa o bucket Gold)
4. `runtime-secret.yml` (segredo de runtime; crie antes do cluster)
5. `04-cluster.yml`
6. `05-etl.yml` (opcional, depois do cluster e dos artefatos ETL)

A aplicacao nao exige nenhum passo extra: o Compose esta embutido no template
do cluster e e publicado sozinho pelo manager 1 quando o Swarm fica pronto. O
template cria o bucket de comprovantes/imagens; o bootstrap recebe os nomes dos
buckets diretamente dos outputs CloudFormation e passa ao backend via `AWS_S3_*`.
Comprovantes ficam privados; imagens em `servicos/` e `usuarios/` podem ser lidas publicamente.

O template **nao constroi imagens**. Se o codigo do backend foi alterado (por
exemplo, para reativar o cache Redis), publique uma nova imagem
`billhebertpdc/studio-essencia-backend:latest` antes de atualizar a stack:

```powershell
docker build -t billhebertpdc/studio-essencia-backend:latest .\studio-many-web-backend
docker push billhebertpdc/studio-essencia-backend:latest
```

Os comandos de CLI estao nas secoes abaixo; o mesmo fluxo pode ser feito pelo
console com os mesmos parametros. O deploy cria um novo Elastic IP; ele pode ser
diferente do endereco anterior, entao atualize integracoes externas que
apontavam para o IP antigo.

## Arquitetura

```text
Internet
   |
   v
Elastic IP unico
   |
   v
Gateway ativo (AZ-A)  --failover-->  Gateway reserva (AZ-B)
Nginx :80/:8080/:15672/:3000          Nginx pronto, sem SG publico
NAT 0.0.0.0/0 -> cluster
   |
   +--> Manager 1 10.20.11.10 (AZ-A)
   +--> Manager 2 10.20.12.10 (AZ-B)
   +--> Manager 3 10.20.13.10 (AZ-C)
   |       |
   |       +--> ingress Swarm --> workers role=app
   |
   +--> MySQL    10.20.11.20 (worker role=database)
   +--> RabbitMQ 10.20.12.20 (worker role=rabbitmq)
   |       +--> Redis (mesmo no do RabbitMQ, /data/redis)
```

O Nginx usa os tres IPs fixos dos managers como upstream. Os managers
participam do ingress routing mesh, mas nao executam tarefas de aplicacao. O
Redis e interno ao cluster: nao tem porta publicada no gateway.

O Data Lake fica fora da VPC:

```text
Lambda api-collector ---> S3 Bronze <--- Lambda mysql-collector
                               |
                               v
                     Glue Bronze -> Silver -> Gold
                               ^
          Step Functions (diario, 06:00 America/Sao_Paulo)
```

## Arquivos do repositorio

| Arquivo | Funcao |
|---|---|
| `01-network.yml` | VPC, duas sub-redes publicas, tres privadas, route tables e security groups |
| `02-gateway.yml` | Dois gateways Nginx/NAT, um EIP (exportado), rotas privadas e agente de failover |
| `03-datalake.yml` | Buckets privados Bronze, Silver, Gold e bucket de artefatos das ETLs |
| `runtime-secret.yml` | Segredo de runtime da aplicação no Secrets Manager; informa o ARN ao cluster |
| `04-cluster.yml` | Tres managers, workers, MySQL/RabbitMQ/Redis, bucket S3 de comprovantes/imagens, EBS, labels e **publicacao automatica da aplicacao** (payload embutido) |
| `05-etl.yml` | Lambdas de coleta, jobs Glue, Step Functions e agendamento diario |
| `cloudformation.yml` | Template legado de stack unica; nao faz parte da arquitetura alvo (ver secao "Template legado") |

Observacoes:

- O `04-cluster.yml` contem o bootstrap do cluster, o Compose, scripts e arquivos
  de provisionamento compactados na linha `AppPayload:`. As fontes mantidas estao
  neste repositorio em `scripts/`, `rabbitmq.conf` e `grafana/`.
- O dashboard do Grafana exibe os indicadores Gold da API. O painel de métricas
  CloudWatch foi removido para não depender de permissões IAM extras no LabRole.
- O `AllowedAdminCidr` da rede tambem controla o acesso direto ao Grafana, WAHA,
  RabbitMQ e SSH. Alinhe `GrafanaAdminCidr` na stack gateway com o mesmo IP `/32`.
- O `05-etl.yml` pressupoe que os pacotes das Lambdas e os scripts do Glue ja
  estejam no bucket de artefatos. O codigo-fonte e o script de empacotamento do
  ETL tambem nao acompanham este repositorio.
- Contrato dos snapshots Gold consumidos pelo backend: `dashboard/data=YYYY-MM-DD/dashboard-data.json`
  e `dados-no-show/data=YYYY-MM-DD/agendamentos.json`. Os jobs Glue externos
  precisam publicar esses nomes/prefixos; sem os artefatos Glue nao ha validacao
  end-to-end da forma/schema dos snapshots.

## Pre-requisitos

- AWS CLI configurada na conta academica (v1 ou v2).
- Key Pair existente na regiao. O mesmo par e usado nos gateways e nos nos.
- `LabInstanceProfile` disponivel. Ele e usado por gateways, managers, workers,
  MySQL e RabbitMQ; o backend usa o perfil para acessar S3 e ler o segredo de
  runtime.
- A role associada ao `LabInstanceProfile` (no laboratorio, `LabRole`) é usada
  pela aplicação para acessar S3 e Secrets Manager. As stacks colocam grants
  nas resource policies do bucket Gold, do bucket de comprovantes e do segredo,
  sem tentar alterar a role preexistente. O laboratório ainda precisa permitir
  `s3:PutBucketPolicy` e `secretsmanager:PutResourcePolicy` ao criar/atualizar
  essas stacks; a role também precisa não ter um `Deny`/permissions boundary que
  bloqueie as chamadas de runtime.
- A stack 05 cria roles proprias para Lambdas, Glue, Step Functions e Scheduler;
  o deployer precisa poder cria-las e anexar policies. Essas permissoes ETL nao
  precisam ser concedidas ao `LabRole` do cluster.
- Permissoes de EC2, Auto Scaling, EBS, CloudFormation, Elastic IP e S3. Para o
  ETL opcional, tambem Secrets Manager, Lambda, Glue, Step Functions e
  EventBridge Scheduler.
- O agente de failover usa o instance profile para chamar as APIs EC2. Se o
  laboratorio bloquear `ec2:AssociateAddress`, `ec2:ReplaceRoute` ou
  `ec2:ModifyInstanceAttribute`, o failover automatico nao funciona; use o
  procedimento manual da secao 9.
- Para o Data Lake/ETL: permissoes de S3, Lambda, Glue, Step Functions,
  EventBridge Scheduler, Secrets Manager e IAM. O AWS Academy pode restringir
  parte desses servicos; valide antes de implantar as stacks 03 e 05.
- Para o ETL: artefatos publicados no bucket ETL e um segredo do Secrets
  Manager com as credenciais do MySQL.

Valide as credenciais:

```powershell
aws sts get-caller-identity
```

## 1. Variaveis

Execute a partir da raiz do repositorio:

```powershell
Set-Location "<caminho-do-repositorio>"

$Region = "us-east-1"
$KeyName = "studio-essencia-key"
$MyIp = (Invoke-RestMethod -Uri "https://checkip.amazonaws.com").Trim()
$MyIp
```

Crie o segredo de runtime antes da stack do cluster usando `runtime-secret.yml`.
Na regiao em que esta criando a infraestrutura, abra CloudFormation, escolha
**Create stack > With new resources (standard)**, envie esse template e use o
nome de stack `studio-runtime-secret`. Gere oito valores diferentes localmente
(por exemplo, `openssl rand -hex 32`) e informe-os nos parametros secretos; nao
os grave no repositorio, em comandos ou em capturas de tela. Todos os parametros
sao `NoEcho` e aceitam apenas hexadecimal; o comando gera 64 caracteres, o
minimo exigido por `JwtSecret` (32 bytes). Mantenha
`ProjectName=studio-essencia` e `Environment=dev` para criar
`studio-essencia/dev/runtime`.

Quando a stack `studio-runtime-secret` terminar em `CREATE_COMPLETE`, copie o
output `AppRuntimeSecretArn` e informe esse valor no parametro de mesmo nome da
stack `04-cluster.yml`. O ARN tambem pode ser consultado pela CLI:

```powershell
$AppRuntimeSecretArn = aws cloudformation describe-stacks `
  --stack-name studio-runtime-secret `
  --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='AppRuntimeSecretArn'].OutputValue" `
  --output text
```

O segredo usa `MYSQL_USER` e `RABBITMQ_USER` iguais a `studio_app` e inicia o
worker de mensagens com e-mail `noop`. A resource policy do segredo concede
`secretsmanager:GetSecretValue` ao `LabRole`; CloudFormation tambem precisa de
permissao para criar o segredo e aplicar a policy. Se o laboratorio negar
`secretsmanager:CreateSecret`, peca ao administrador uma role/permissao aprovada:
essa stack nao contorna as restricoes IAM. O recurso tem `DeletionPolicy: Retain` para evitar apagar o
segredo ao remover a stack.

Para SMTP autenticado, atualize o segredo incluindo `MAIL_USERNAME`,
`MAIL_PASSWORD` e `EMAIL_PROVIDER=smtp` (alem dos demais campos de configuracao);
com `EMAIL_PROVIDER=noop`, os campos de usuario e senha de e-mail ficam vazios.
Rotacionar as senhas do MySQL e RabbitMQ tambem exige atualizar as credenciais
nos servicos/bancos com volumes persistentes, nao apenas no Secrets Manager.
Guarde os valores gerados em um cofre seguro seu: `NoEcho` mascara os valores no
CloudFormation, mas nao permite recupera-los depois. Nao atualize/recrie essa
stack sem planejar a rotacao coordenada do segredo e das credenciais dos servicos.

Use a mesma regiao para todas as stacks e para o segredo, por exemplo
`us-east-1` no laboratorio atual. Os templates sao agnosticos de regiao, exceto
o template legado `cloudformation.yml`, que fixa AZs de `us-east-1`. Use
`$MyIp/32` em `AllowedAdminCidr`; isso libera SSH no gateway,
SSH/SFTP via ProxyCommand, RabbitMQ, WAHA e a porta direta Grafana 3001. Use o
mesmo CIDR no parametro `GrafanaAdminCidr` da stack gateway. A rota
`http://<EIP>:3001/grafana/` tambem aplica allow/deny no Nginx e exige login
Grafana.

## 2. Validar os templates

```powershell
aws cloudformation validate-template `
  --template-body file://01-network.yml --region $Region

aws cloudformation validate-template `
  --template-body file://02-gateway.yml --region $Region

aws cloudformation validate-template `
  --template-body file://03-datalake.yml --region $Region

aws cloudformation validate-template `
  --template-body file://runtime-secret.yml --region $Region

aws cloudformation validate-template `
  --template-body file://04-cluster.yml --region $Region

aws cloudformation validate-template `
  --template-body file://05-etl.yml --region $Region
```

## 3. Rede

```powershell
aws cloudformation deploy `
  --stack-name studio-network `
  --template-file 01-network.yml `
  --parameter-overrides `
    ProjectName=studio-essencia `
    Environment=dev `
    AllowedWebCidr=0.0.0.0/0 `
    AllowedAdminCidr="$MyIp/32" `
  --region $Region
```

A stack de rede nao cria o EIP nem as rotas default privadas. Isso e feito pela
stack dos gateways.

Os CIDRs padrao sao `10.20.0.0/16` (VPC), `10.20.1.0/24` e `10.20.2.0/24`
(publicas) e `10.20.11.0/24` a `10.20.13.0/24` (privadas). Eles podem ser
alterados por `VpcCidr`, `PublicSubnet1Cidr`, `PublicSubnet2Cidr`,
`PrivateSubnet1Cidr`, `PrivateSubnet2Cidr` e `PrivateSubnet3Cidr`; nesse caso,
ajuste tambem os IPs fixos de gateways, managers, MySQL e RabbitMQ.

## 4. Gateways

```powershell
aws cloudformation deploy `
  --stack-name studio-gateway `
  --template-file 02-gateway.yml `
  --parameter-overrides `
    NetworkStackName=studio-network `
    ProjectName=studio-essencia `
    Environment=dev `
    KeyName=$KeyName `
    GatewayInstanceType=t3.micro `
    GatewayRootVolumeSize=8 `
    GrafanaAdminCidr="$MyIp/32" `
    Manager1PrivateIp=10.20.11.10 `
    Manager2PrivateIp=10.20.12.10 `
    Manager3PrivateIp=10.20.13.10 `
  --region $Region
```

O gateway ativo fica na AZ-A e recebe o EIP. O reserva fica na AZ-B, com o mesmo
Nginx/NAT, mas sem o security group de aplicacao. O agente do reserva monitora o
ativo e promove a reserva quando necessario.

O EIP e o unico endpoint web divulgado. Para o bootstrap, as duas instancias
gateway recebem IPv4 publico automatico; na reserva, esse IP nao abre 80, 8080,
15672 nem 3000; apenas SSH de management fica disponivel. Se voce exigir
literalmente nenhum IPv4 automatico, use uma AMI pre-configurada e remova o IP
automatico depois do bootstrap.

Parametros opcionais do failover: `CheckIntervalSeconds` (15 s),
`FailureThreshold` (4) e `ArmedAfterChecks` (3). Os IPs privados dos gateways
podem ser alterados por `Gateway1PrivateIp`/`Gateway2PrivateIp`; mantenha-os nas
sub-redes publicas AZ-A e AZ-B.

Saidas:

```powershell
aws cloudformation describe-stacks `
  --stack-name studio-gateway `
  --region $Region `
  --query "Stacks[0].Outputs" `
  --output table
```

Guarde `PublicIp`, `NginxHealthUrl`, `EipAllocationId`,
`ActiveGatewayInstanceId` e `StandbyGatewayInstanceId`.

Antes do cluster, valide:

```powershell
$GatewayIp = aws cloudformation describe-stacks `
  --stack-name studio-gateway `
  --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='PublicIp'].OutputValue" `
  --output text

Invoke-RestMethod "http://$GatewayIp/nginx-health"
```

O retorno esperado e `ok`. O Nginx pode responder 502 nas portas da aplicacao
enquanto os managers ainda nao existem; o health acima testa o processo.

## 5. Cluster

Pela AWS CLI, a partir da raiz do repositorio:

Antes deste passo, crie a stack `studio-datalake` conforme a secao 10.1. O
cluster importa o export do nome do bucket Gold publicado por ela. O parametro
SSM da stack 03 permanece disponivel para compatibilidade, mas nao e usado pelo
bootstrap do cluster.

```powershell
aws cloudformation deploy `
  --stack-name studio-cluster `
  --template-file 04-cluster.yml `
  --parameter-overrides `
    NetworkStackName=studio-network `
    GatewayStackName=studio-gateway `
    ProjectName=studio-essencia `
    Environment=dev `
    KeyName=$KeyName `
    ManagerInstanceType=t3.micro `
    WorkerInstanceType=t3.small `
    DataInstanceType=t3.medium `
    WorkerCount=2 `
    WorkerMaxSize=2 `
    RootVolumeSize=20 `
    DataVolumeSize=20 `
    Manager1PrivateIp=10.20.11.10 `
    Manager2PrivateIp=10.20.12.10 `
    Manager3PrivateIp=10.20.13.10 `
    MySqlPrivateIp=10.20.11.20 `
    RabbitMqPrivateIp=10.20.12.20 `
    AppRuntimeSecretArn=$AppRuntimeSecretArn `
    DataLakeStackName=studio-datalake `
  --region $Region
```

O nome do bucket Gold e obtido automaticamente do output exportado pela stack 03.
Confirme que `ProjectName=essencia-lake` e `Environment=dev` correspondem ao
bucket onde a ETL publica os dados. Para conferir o bucket de comprovantes
criado pelo cluster, consulte o output:

```powershell
$ComprovantesBucket = aws cloudformation describe-stacks `
  --stack-name studio-cluster --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='ComprovantesBucketName'].OutputValue" --output text
```

Esse output só existe após a primeira criação do cluster. O backend já recebe o
nome automaticamente no bootstrap; a stack ETL não precisa desse bucket.

A arquitetura completa tem `N + 7` instancias: `N` workers de aplicacao, 3
managers, 2 gateways, 1 MySQL e 1 RabbitMQ. O Redis e um servico no mesmo no do
RabbitMQ, nao uma instancia extra. A stack do cluster cria `N + 5` (workers,
managers, MySQL e RabbitMQ); os 2 gateways vem da stack anterior.
No AWS Academy, use **`N=2`**: sao 9 instancias running. `N=3` exigiria 10;
para caber em 9 seria preciso parar o gateway reserva (perdendo o failover) ou
outro papel. Lambda apenas automatiza start/stop; ela nao cria capacidade nem
resolve o limite de 9 running. O bucket S3 de comprovantes tambem e criado por
essa stack e nao consome instancias.

O root de 8 GiB nao acomoda a imagem do WAHA; o default atual e 20 GiB. Para
reaproveitar volumes de dados retidos (por exemplo, apos remover a stack do
cluster), informe os IDs dos volumes existentes. Adicione ao comando de deploy:

```powershell
    MySqlDataVolumeId=vol-... `
    RabbitMqDataVolumeId=vol-... `
```

Os volumes precisam estar na AZ-A e AZ-B, respectivamente, e ter o filesystem
com a label `studio-data`. Com esses parametros, o template anexa os volumes
existentes em vez de criar volumes novos. EBS pode crescer in-place, mas nao
encolher; monitore o espaco de imagens Docker e os logs no disco raiz.

Nao atualize uma stack em execucao apenas para mudar `RootVolumeSize`: uma
atualizacao pode substituir managers/nos de dados e criar instancias temporarias
acima do limite de 9. Na ultima execucao, os volumes dos workers foram
expandidos in-place para 20 GiB; uma mudanca global deve ser feita recriando a
stack com backup ou aplicando `modify-volume` + `growpart`/`resize2fs`.

Os managers usam IPs fixos porque o Nginx aponta para eles. Os workers de
aplicacao usam o Auto Scaling Group nas tres sub-redes privadas. MySQL e
RabbitMQ sao instancias unicas; nao sao alta disponibilidade. O Redis roda no
mesmo no do RabbitMQ e tambem e ponto unico, mas e apenas cache: se ele cair, o
backend segue lendo do MySQL e registra um aviso no log, gracas ao
`CacheErrorHandler`.

O `docker swarm init` fixa o pool overlay em `172.30.0.0/16` (`/24` por rede)
para nao colidir com a VPC `10.20.0.0/16`.

**Publicacao automatica da aplicacao:** o `04-cluster.yml` embute o bootstrap,
Compose e configuracoes no user-data do manager 1 (payload TAR.GZ/base64 na linha
`AppPayload:`). O manager 1 extrai em `/opt/studio/` e inicia o deploy em
background: ele espera os nos `Ready` e as labels de papel, le o
JSON de runtime no Secrets Manager e cria Docker secrets imutaveis, com nomes
versionados pelo hash do conteudo e sem exportar valores secretos para o shell.
Exporta `API_BASE_URL` e `CORS_ALLOWEDORIGINS` com o EIP importado da stack
`studio-gateway` (output `PublicIp`, exportado como
`${AWS::StackName}-PublicIp`) e roda `docker stack deploy`. A stack do cluster
conclui antes disso; o progresso fica em `/var/log/studio-app-deploy.log` no
manager 1.

As fontes do Compose/bootstrap estao em `scripts/` e as configuracoes do Grafana
em `grafana/`. O bootstrap tambem registra essas configuracoes como Docker configs
versionadas pelo SHA-256. Regenere o payload antes de implantar alteracoes:

```powershell
python scripts/build-app-payload.py
```

A stack publicada tem oito servicos, incluindo o worker de mensagens, Redis e
Grafana. O Grafana fica
em `http://<EIP>:3001/grafana/`, protegido por `GrafanaAdminCidr` no Nginx,
`AllowedAdminCidr` no security group e autenticacao propria do Grafana. A senha
admin e fornecida via Docker secret derivado de `GRAFANA_ADMIN_PASSWORD`. O
dashboard nao consulta CloudWatch; nao ha access keys no Compose. As consultas
dos coletores assumem `ProjectName=essencia-lake` e `Environment=dev`; ajuste as
dimensoes no dashboard JSON se esses parametros mudarem.

Saidas uteis:

```powershell
aws cloudformation describe-stacks `
  --stack-name studio-cluster `
  --region $Region `
  --query "Stacks[0].Outputs" `
  --output table
```

## 6. Acesso administrativo

Nao ha IP publico nos managers nem nos workers. Use o gateway como
`ProxyCommand`. O `ssh -J` do OpenSSH no Windows tem um bug com IP literal
entre colchetes; o formato abaixo e o que funciona no laboratorio:

```powershell
$GatewayIp = aws cloudformation describe-stacks `
  --stack-name studio-gateway `
  --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='PublicIp'].OutputValue" `
  --output text

ssh -F "C:\Users\<voce>\.ssh\studio-config" studio-manager-1
```

Exemplo de `C:\Users\<voce>\.ssh\studio-config` (substitua o EIP e o caminho da
chave):

```text
Host studio-gateway
    HostName <EIP>
    User ubuntu
    IdentityFile C:\Users\<voce>\.ssh\studio-essencia-key.pem

Host studio-manager-1
    HostName 10.20.11.10
    User ubuntu
    IdentityFile C:\Users\<voce>\.ssh\studio-essencia-key.pem
    ProxyCommand ssh -W %h:%p studio-gateway
```

Apos criar a stack do gateway, atualize o `HostName` do bloco `studio-gateway`
no seu arquivo local com o novo EIP (o `$GatewayIp` acima ou a aba Outputs da
stack). Enquanto o laboratorio estiver destruido, o arquivo usa `192.0.2.1` de
proposito para nao tentar conexoes com um EIP liberado.

Dentro do manager 1:

```bash
docker node ls
docker info --format '{{.Swarm.LocalNodeState}}'
systemctl status swarm-token.service --no-pager
systemctl status swarm-labeler.service --no-pager
```

Os managers devem aparecer com `ManagerStatus: Leader` ou `Reachable`. O
labeler aplica automaticamente:

- `role=manager` nos managers;
- `role=app` nos workers de aplicacao;
- `role=database` no MySQL;
- `role=rabbitmq` no RabbitMQ (e no Redis, que roda no mesmo no).

Nao rotule manualmente os nos; os hostnames `manager-*`, `app-worker-*`,
`mysql-data` e `rabbitmq-data` sao usados pelo labeler. O Redis usa as
constraints `role=rabbitmq` e `node.hostname == rabbitmq-data`.

## 7. Aplicacao: automatica (com re-publicacao manual)

Nao ha o que publicar manualmente no fluxo normal: a stack `studio-cluster`
ja embute o Compose e o manager 1 publica o stack sozinho quando o Swarm fica
pronto (ver secao 5). Acompanhe:

```powershell
ssh -F "$HOME\.ssh\studio-config" studio-manager-1 `
  "sudo tail -n 40 /var/log/studio-app-deploy.log"
ssh -F "$HOME\.ssh\studio-config" studio-manager-1 `
  "sudo docker stack services studio-essencia"
```

Re-publicacao manual (novo pull das imagens `:latest`, ou mudar `API_BASE_URL`
depois de uma troca de EIP). O payload ja fica no manager 1 em `/opt/studio/d.sh`:

```powershell
ssh -F "$HOME\.ssh\studio-config" studio-manager-1 `
  "sudo bash /opt/studio/d.sh <EIP> run"
```

Acompanhe:

```bash
docker stack services studio-essencia
docker service ps studio-essencia_studio-essencia-backend
docker service ps studio-essencia_mysql
docker service ps studio-essencia_rabbitmq
docker service ps studio-essencia_redis
```

O deploy automatico considera a aplicacao pronta quando os **8 servicos**
estao em `1/1` (`mysql`, `rabbitmq`, `redis`, `waha`, `backend`, worker,
frontend e Grafana).

### Cache Redis

O backend usa o Redis para cachear a listagem de servicos (`servicos`), com TTL
de 10 minutos. Alteracoes em servicos, categorias, profissionais, perfis ou
horarios invalidam a cache. Se o Redis estiver fora, o backend registra um
aviso e continua consultando o MySQL.

Para inspecionar:

```bash
docker service ps studio-essencia_redis
docker service logs --tail 100 studio-essencia_redis
docker exec $(docker ps -q -f name=studio-essencia_redis) redis-cli ping
docker exec $(docker ps -q -f name=studio-essencia_redis) redis-cli --scan --pattern 'servicos*'
```

O `ping` deve retornar `PONG`. Depois de uma alteracao de servico, as chaves
`servicos*` devem desaparecer e ser recriadas na proxima listagem. O Redis usa
`--appendonly yes`, com AOF em `/data/redis` no no `rabbitmq-data`.

Se o no `rabbitmq-data` ja existia antes desta mudanca, o user-data nao roda de
novo em um update de stack. Antes de atualizar, crie o diretorio com o UID do
Redis (rode no no de dados, via gateway):

```bash
sudo install -d -m 0770 /data/redis
sudo chown 999:999 /data/redis
```

Se um servico ficar `Pending`, confira os labels:

```bash
docker node ls
docker node inspect <ID> --format '{{json .Spec.Labels}}'
```

## 8. Acessar

Use sempre o mesmo EIP:

- Frontend: `http://<EIP>/`
- Swagger/API: `http://<EIP>:8080/swagger-ui.html`
- RabbitMQ: `http://<EIP>:15672` (credenciais definidas no secret runtime)
- WAHA: `http://<EIP>:3000`
- Grafana: `http://<EIP>:3001/grafana/` (login `admin`, senha guardada em Secrets Manager)
- Health do Nginx: `http://<EIP>/nginx-health`

RabbitMQ, WAHA e Grafana sao liberados apenas para `AllowedAdminCidr`. Para o
Grafana, passe o mesmo CIDR no parametro `GrafanaAdminCidr` da stack gateway.
WAHA inicia com API key e senha do dashboard habilitadas, obtidas do secret de
runtime; nao ha credenciais padrao admin/admin.

As credenciais do painel RabbitMQ sao `RABBITMQ_USER`/`RABBITMQ_PASSWORD` do
segredo runtime. O worker de mensagens se conecta como esse mesmo usuario; se o
RabbitMQ ja tiver sido inicializado em um volume persistente com outra senha,
atualize-a no broker antes de trocar o secret.

## 9. Failover e failback

O agente no gateway reserva verifica a porta 80 do gateway ativo. Depois de
ficar armado, ele promove a reserva quando o ativo falha:

1. desassocia o EIP do ativo;
2. associa o EIP a reserva;
3. anexa o security group publico a reserva e remove do ativo;
4. substitui `0.0.0.0/0` nas tres route tables privadas;
5. permanece em espera, sem failback automatico; o retorno e manual.

Teste controlado (derrubar o gateway ativo):

```powershell
$ActiveId = aws cloudformation describe-stacks `
  --stack-name studio-gateway `
  --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='ActiveGatewayInstanceId'].OutputValue" `
  --output text

aws ec2 stop-instances --instance-ids $ActiveId --region $Region
```

A deteccao leva aproximadamente 1 minuto com os valores padrao. O failover foi
validado no laboratorio: o EIP passou para a reserva em menos de 1 minuto e o
frontend continuou em 200. As rotas privadas sao atualizadas pelo agente, mas o
EC2 pode levar alguns segundos para refletir a mudanca; confirme com
`aws ec2 describe-route-tables` antes de concluir. Valide:

```powershell
$GatewayIp = aws cloudformation describe-stacks `
  --stack-name studio-gateway --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='PublicIp'].OutputValue" `
  --output text

Invoke-RestMethod "http://$GatewayIp/nginx-health"
```

Depois, inicie o gateway original, espere a instancia ficar `running` e faca o
failback manual quando o Nginx estiver saudavel. O failback nao e automatico;
use os comandos abaixo (assumindo `$Region` definido na secao 1).

```powershell
$NetworkStack = "studio-network"

$ActiveId = aws cloudformation describe-stacks `
  --stack-name studio-gateway --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='ActiveGatewayInstanceId'].OutputValue" `
  --output text

$StandbyId = aws cloudformation describe-stacks `
  --stack-name studio-gateway --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='StandbyGatewayInstanceId'].OutputValue" `
  --output text

$EipAlloc = aws cloudformation describe-stacks `
  --stack-name studio-gateway --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='EipAllocationId'].OutputValue" `
  --output text

aws ec2 start-instances --instance-ids $ActiveId --region $Region
aws ec2 wait instance-running --instance-ids $ActiveId --region $Region
```

Confirme o Nginx do gateway original a partir do manager 1:

```powershell
ssh -F "$HOME\.ssh\studio-config" studio-manager-1 `
  "curl -fsS http://10.20.1.10/nginx-health"
```

Mova o EIP de volta:

```powershell
$AssociationId = aws ec2 describe-addresses `
  --allocation-ids $EipAlloc --region $Region `
  --query "Addresses[0].AssociationId" --output text

if ($AssociationId -and $AssociationId -ne "None") {
  aws ec2 disassociate-address --association-id $AssociationId --region $Region
}

aws ec2 associate-address `
  --allocation-id $EipAlloc `
  --instance-id $ActiveId `
  --allow-reassociation `
  --region $Region
```

Reanexe o security group publico ao gateway original e remova da reserva. O
`modify-instance-attribute --groups` substitui a lista inteira, por isso inclua
tambem os SGs de management e NAT:

```powershell
$MgmtSg = aws cloudformation describe-stacks `
  --stack-name $NetworkStack --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='GatewayManagementSecurityGroupId'].OutputValue" `
  --output text

$NatSg = aws cloudformation describe-stacks `
  --stack-name $NetworkStack --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='GatewayNatSecurityGroupId'].OutputValue" `
  --output text

$AppSg = aws cloudformation describe-stacks `
  --stack-name $NetworkStack --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='GatewayAppSecurityGroupId'].OutputValue" `
  --output text

aws ec2 modify-instance-attribute `
  --instance-id $ActiveId --groups $MgmtSg $NatSg $AppSg --region $Region

aws ec2 modify-instance-attribute `
  --instance-id $StandbyId --groups $MgmtSg $NatSg --region $Region
```

Atualize as rotas privadas:

```powershell
$RouteTables = @(
  (aws cloudformation describe-stacks --stack-name $NetworkStack --region $Region --query "Stacks[0].Outputs[?OutputKey=='PrivateRouteTable1Id'].OutputValue" --output text),
  (aws cloudformation describe-stacks --stack-name $NetworkStack --region $Region --query "Stacks[0].Outputs[?OutputKey=='PrivateRouteTable2Id'].OutputValue" --output text),
  (aws cloudformation describe-stacks --stack-name $NetworkStack --region $Region --query "Stacks[0].Outputs[?OutputKey=='PrivateRouteTable3Id'].OutputValue" --output text)
)

foreach ($RouteTable in $RouteTables) {
  aws ec2 replace-route `
    --route-table-id $RouteTable `
    --destination-cidr-block 0.0.0.0/0 `
    --instance-id $ActiveId `
    --region $Region
}
```

Valide `http://$GatewayIp/nginx-health` depois do failback.

O mesmo procedimento pode ser usado para um failover manual de emergencia,
apontando o EIP, os SGs e as rotas para `$StandbyId` em vez de `$ActiveId`.
Nao atualize a stack do gateway enquanto o EIP estiver na reserva: o
CloudFormation pode tentar reaplicar a associacao original do EIP e as rotas.
Se precisar atualizar, faca o failback antes.

## 10. Data Lake e ETL

O Data Lake (stack 03) precisa existir antes da stack 04, por causa da
referencia CloudFormation ao bucket Gold. A stack ETL (05) e
opcional; ela usa a VPC, o NAT e o MySQL das stacks 01, 02 e 04.

### 10.1 Buckets do Data Lake

```powershell
aws cloudformation deploy `
  --stack-name studio-datalake `
  --template-file 03-datalake.yml `
  --parameter-overrides `
    ProjectName=essencia-lake `
    Environment=dev `
  --region $Region
```

A stack cria quatro buckets privados, com versionamento, criptografia AES256,
bloqueio de acesso publico e politica que nega HTTP sem TLS. O nome segue
`<ProjectName>-<Environment>-<AccountId>-<Region>-<camada>`:

- `...-bronze`: dados brutos;
- `...-silver`: dados processados;
- `...-gold`: dados refinados;
- `...-etl`: pacotes das Lambdas, scripts do Glue e arquivos temporarios.

Todos usam `DeletionPolicy: Retain`: continuam na AWS depois que a stack e
removida e podem gerar custos. Para exclui-los, esvazie todas as versoes e
delete markers e apague os buckets manualmente.

### 10.2 Artefatos esperados

Antes de criar a stack 05, publique os artefatos no bucket ETL. A
`ArtifactVersion` informada no deploy precisa ser o prefixo usado aqui:

```text
s3://<bucket-etl>/lambda/<ArtifactVersion>/api-collector.zip
s3://<bucket-etl>/lambda/<ArtifactVersion>/mysql-collector.zip
s3://<bucket-etl>/glue/<ArtifactVersion>/api_bronze_to_silver.py
s3://<bucket-etl>/glue/<ArtifactVersion>/sql_api_to_silver.py
s3://<bucket-etl>/glue/<ArtifactVersion>/no_show_silver_to_gold.py
s3://<bucket-etl>/glue/<ArtifactVersion>/dashboard_silver_to_gold.py
```

Exemplo de upload (com os arquivos empacotados localmente):

```powershell
$EtlBucket = aws cloudformation describe-stacks `
  --stack-name studio-datalake --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='EtlArtifactsBucketName'].OutputValue" `
  --output text

aws s3 cp api-collector.zip "s3://$EtlBucket/lambda/v1/api-collector.zip"
aws s3 cp mysql-collector.zip "s3://$EtlBucket/lambda/v1/mysql-collector.zip"
aws s3 cp api_bronze_to_silver.py "s3://$EtlBucket/glue/v1/api_bronze_to_silver.py"
aws s3 cp sql_api_to_silver.py "s3://$EtlBucket/glue/v1/sql_api_to_silver.py"
aws s3 cp no_show_silver_to_gold.py "s3://$EtlBucket/glue/v1/no_show_silver_to_gold.py"
aws s3 cp dashboard_silver_to_gold.py "s3://$EtlBucket/glue/v1/dashboard_silver_to_gold.py"
```

O codigo-fonte dos coletores e das transformacoes nao esta neste repositorio;
a stack 05 apenas referencia os objetos acima.

### 10.3 Segredo do MySQL

O coletor SQL le as credenciais do Secrets Manager em um JSON contendo `username`
e `password` do MySQL. Grave `mysql-etl-secret.json` localmente, protegido, e
crie/atualize o secret sem expor a senha em argumentos:

Obtenha o valor `MYSQL_PASSWORD` do seu cofre local de segredos e escreva o JSON
sem imprimir o conteudo no terminal; nao copie o marcador de exemplo como senha.
O usuario e a senha devem corresponder ao segredo runtime do cluster; por padrao,
o usuario e `studio_app`. Estrutura esperada do arquivo local:

```json
{"username":"studio_app","password":"<MYSQL_PASSWORD do cofre local>"}
```

```powershell
aws secretsmanager create-secret `
  --name studio-essencia/mysql `
  --region $Region `
  --secret-string file://mysql-etl-secret.json
```

Se o segredo ja existir:

```powershell
aws secretsmanager put-secret-value `
  --secret-id studio-essencia/mysql `
  --region $Region `
  --secret-string file://mysql-etl-secret.json
```

Apague o arquivo local protegido apos o uso. As credenciais precisam ser as mesmas usadas pela aplicacao e pelo MySQL. O ARN
e passado no parametro `DatabaseSecretArn`.

### 10.4 Stack do ETL

```powershell
$Eip = aws cloudformation describe-stacks `
  --stack-name studio-gateway --region $Region `
  --query "Stacks[0].Outputs[?OutputKey=='PublicIp'].OutputValue" `
  --output text

$DbSecretArn = aws secretsmanager describe-secret `
  --secret-id studio-essencia/mysql `
  --region $Region `
  --query ARN --output text

aws cloudformation deploy `
  --stack-name studio-etl `
  --template-file 05-etl.yml `
  --parameter-overrides `
    ProjectName=essencia-lake `
    Environment=dev `
    DataLakeStackName=studio-datalake `
    NetworkStackName=studio-network `
    SpringApiBaseUrl="http://$Eip:8080" `
    DatabaseSecretArn=$DbSecretArn `
    DatabaseHost=10.20.11.20 `
    DatabasePort=3306 `
    DatabaseName=studioessencia `
    ArtifactVersion=v1 `
  --capabilities CAPABILITY_IAM `
  --region $Region
```

`SpringApiBaseUrl` deve ser a URL base da API, sem o path
`/analise/agendamentos`.

Parametros opcionais:

- `SpringApiTokenSecretArn`: ARN de um segredo com o token Bearer da API;
- `Latitude` e `Longitude`: coordenadas usadas na coleta meteorologica;
- `ScheduleState=DISABLED`: cria o agendamento desligado;
- `DashboardSchemaS3Uri`: URI `s3://...` do JSON Schema do dashboard; sem ela,
  a etapa dashboard -> Gold e ignorada;
- `DnsResolverIp`: IP do resolver DNS da VPC (default `10.20.0.2`). Ajuste se o
  `VpcCidr` da stack de rede nao for `10.20.0.0/16`.

A stack cria:

- Lambda `api-collector`: coleta agendamentos e previsao meteorologica e grava
  o bruto no Bronze;
- Lambda `mysql-collector`: extrai snapshots do MySQL para o Bronze; roda na
  VPC, nas sub-redes privadas, e usa o NAT do gateway ativo;
- jobs Glue: API Bronze -> Silver, SQL/API -> Silver, no-show Silver -> Gold e
  dashboard Silver -> Gold;
- Step Functions `daily-etl`: orquestra as coletas e os jobs;
- EventBridge Scheduler: executa o pipeline diariamente as 06:00 no horario de
  Sao Paulo.

Acompanhe as execucoes no console do Step Functions, nos logs do CloudWatch
(`/aws/lambda/essencia-lake-dev-api-collector` e
`/aws/lambda/essencia-lake-dev-mysql-collector`) e no historico dos jobs do
Glue.

> **DNS do ETL:** o security group da Lambda ETL libera saida para o MySQL,
> HTTPS (443) e DNS da VPC (UDP/TCP 53) no IP `DnsResolverIp`. O default e
> `10.20.0.2`, o resolver da VPC `10.20.0.0/16`; se voce mudou o `VpcCidr` da
> stack de rede, ajuste esse parametro no deploy da stack 05.

## 11. Dados e backup

MySQL e RabbitMQ usam volumes EBS dedicados, com `DeletionPolicy: Retain`.
Os bind mounts sao:

- MySQL: `/data/mysql`
- RabbitMQ: `/data/rabbitmq`
- Redis: `/data/redis` (no mesmo volume do RabbitMQ, com AOF habilitado)

Os volumes continuam existindo quando a stack do cluster e removida. Eles nao
sao backup: se a instancia ou o volume for perdido, os dados podem ser perdidos.
O Redis e cache e pode ser reconstruido a partir do MySQL, mas o AOF evita
perder a cache em um restart normal do servico.
Antes de uso real, configure snapshot EBS, teste a restauracao e defina RPO/RTO.
Na ultima migracao foram criados snapshots EBS dos dois volumes; no teardown de
2026-10-29 os volumes e os snapshots foram excluidos junto com o restante do
projeto. **Nao existe backup atual na AWS.** O procedimento de restauracao
logica (dump/restore do MySQL e definicoes do RabbitMQ) tambem continua
pendente de implementacao e teste como rotina.

Para criar um snapshot manual:

```powershell
aws ec2 create-snapshot --region $Region --volume-id <volume-id> `
  --description "backup manual studio-essencia"
```

Para restaurar, crie um volume na mesma AZ a partir do snapshot, anexe-o ao no
de dados, monte em `/data` e valide MySQL/RabbitMQ antes de liberar a aplicacao.
Um snapshot maior nao pode ser restaurado em um volume menor.

Os buckets do Data Lake e o bucket de comprovantes do cluster usam
versionamento e `Retain`. O bucket do cluster mantem comprovantes privados, mas
libera `s3:GetObject` publico apenas para `servicos/*` e `usuarios/*`, porque o
frontend usa as URLs diretamente em `<img>`. Eles tambem nao sao backup:
versionamento protege contra sobrescrita e exclusao acidental, mas nao substitui
uma copia em outra conta/regiao.

MySQL e RabbitMQ continuam sendo pontos unicos de falha; uma falha de AZ que
contenha o MySQL derruba o banco. O Redis compartilha o no do RabbitMQ; se ele
cair, o backend degrada para consultas ao MySQL e volta a cachear quando o
servico reiniciar.

## 12. Custo, cotas e limite de 9 instancias

- Instancias: `N + 7`; com `N=2`, sao 9 running. O Redis nao adiciona instancia.
- vCPU aproximado: `14 + 2N`; com `N=2`, 18 vCPU.
- Tipos padrao: `t3.micro` (2 gateways e 3 managers), `t3.small` (2 workers) e
  `t3.medium` (2 nos de dados: MySQL e RabbitMQ+Redis).
- Volumes: 20 GiB de root nos nos do cluster (8 GiB falhou no WAHA) e 8 GiB
  nos gateways; 20 GiB de dados para novos volumes MySQL e RabbitMQ (Redis
  incluido no volume do RabbitMQ).
- Um Elastic IP.
- Sem NLB e sem NAT Gateway.
- Data Lake/ETL: S3, Lambda, Glue, Step Functions e Scheduler ficam fora da
  cota de instancias EC2, mas geram custo e podem ser restritos no AWS Academy.

O limite do AWS Academy e de **9 instancias running**. A configuracao `N=2`
usa exatamente 9 e e a maior capacidade que cabe no laboratorio sem sacrificar
um manager, o gateway reserva ou os nos de dados. `N=3` seriam 10 running; o
laboratorio termina a decima automaticamente (confirmado via CloudTrail).

Lambda/start-stop nao e necessario para `N=2`. Se no futuro o desenho for para
`N=3`, a unica forma de manter 9 running seria parar o gateway reserva (ou outro
papel) e subir um terceiro worker; isso elimina o failover de entrada e piora a
disponibilidade. A Lambda poderia automatizar essa troca, mas nao cria
capacidade. Nao implemente esse caminho sem aceitar explicitamente essa perda e
testar a role/capacidade.

O default de 20 GiB de root e necessario para o WAHA; ainda assim, imagens
Docker, logs e dados podem encher o disco. Monitore `df -h` e aumente
`RootVolumeSize` ou `DataVolumeSize` se necessario (EBS nao encolhe in-place).

Confirme no AWS Academy as cotas de instancias, vCPU, EIP, EBS e a permissao de
criar os recursos. Se a cota nao permitir `N + 7`, reduza `WorkerCount`; nao
remova managers, AZs ou o gateway reserva sem registrar a perda de resiliencia.

## 13. Remocao e teardown

Nao ha script de teardown neste repositorio. Remova as stacks nesta ordem para
respeitar as importacoes entre elas:

1. `studio-etl` (se existir)
2. `studio-datalake` (se existir; os buckets ficam retidos)
3. `studio-cluster`
4. `studio-gateway`
5. `studio-network`

```powershell
$Stacks = @(
  "studio-etl",
  "studio-datalake",
  "studio-cluster",
  "studio-gateway",
  "studio-network"
)

foreach ($Stack in $Stacks) {
  aws cloudformation describe-stacks --stack-name $Stack --region $Region *> $null
  if ($LASTEXITCODE -eq 0) {
    Write-Host "Removendo $Stack..."
    aws cloudformation delete-stack --stack-name $Stack --region $Region
    aws cloudformation wait stack-delete-complete --stack-name $Stack --region $Region
  }
}
```

A remocao das stacks retem os volumes EBS do MySQL e do RabbitMQ (com o AOF do
Redis) e os quatro buckets do Data Lake, alem do bucket de comprovantes do
cluster. Depois de confirmar que os dados podem ser descartados:

- volumes: liste por `tag:Project=studio-essencia` e exclua com
  `aws ec2 delete-volume`;
- snapshots: liste os snapshots do projeto e exclua com
  `aws ec2 delete-snapshot`;
- buckets: esvazie todas as versoes e delete markers e apague cada bucket
  (o versionamento impede que `aws s3 rm --recursive` sozinho remova o bucket);
- key pair: nao e removida pelas stacks.

```powershell
aws ec2 describe-volumes `
  --region $Region `
  --filters "Name=tag:Project,Values=studio-essencia" `
  --query "Volumes[].{Id:VolumeId,AZ:AvailabilityZone,Size:Size}" `
  --output table
```

O teardown de 2026-10-29 excluiu volumes e snapshots do projeto; nao ha
recursos ou backup ativos confirmados neste README. Confirme no console antes
de concluir que nao ha custo residual.

## Diagnostico rapido

### Gateway sem NAT

No gateway ativo:

```bash
sudo systemctl status studio-nat.service --no-pager
sudo iptables -t nat -L POSTROUTING -n -v
sudo sysctl net.ipv4.ip_forward
```

### Worker nao entra no Swarm

```bash
sudo cloud-init status --long
sudo tail -n 100 /var/log/cloud-init-output.log
```

No manager:

```bash
systemctl status swarm-token.service --no-pager
curl -i http://10.20.11.10:8081/worker-token
```

### Nginx retorna 502/503

Confira os servicos e os labels:

```bash
docker service ls
docker node ls
docker service ps studio-essencia_studio-essencia-front
```

O Nginx aponta para os managers; o ingress do Swarm precisa estar ativo neles.
Se os servicos estiverem `Pending`, o labeler ainda nao aplicou as labels ou nao
ha worker de aplicacao suficiente.

### CORS bloqueado no navegador

Se o site abre, mas o console mostra "No 'Access-Control-Allow-Origin' header"
chamando a API em `:8080`, o problema e o `Host` reescrito pelo Nginx do gateway.
O bloco `listen 8080` de `/etc/nginx/conf.d/studio.conf` precisa enviar o Host
**com a porta** para o backend; caso contrario o Spring ve a chamada
(origem `http://IP`) como mesma origem do `Host: IP` recebido e nao devolve o
cabecalho CORS.

Nos dois gateways (o template ja foi corrigido em 2026-10-29; em gateways criados
antes disso, faca o hotfix ao vivo):

```bash
sudo sed -i 's/proxy_set_header Host $host;/proxy_set_header Host $http_host;/' /etc/nginx/conf.d/studio.conf
sudo nginx -t && sudo systemctl reload nginx
```

Teste de confirmacao:

```bash
curl -i -H 'Origin: http://<EIP>' 'http://<EIP>:8080/servicos?ativo=true'
```

Deve conter `Access-Control-Allow-Origin: http://<EIP>`.

### Failover nao aconteceu

No gateway reserva:

```bash
sudo systemctl status studio-failover.service --no-pager
sudo journalctl -u studio-failover.service -n 100 --no-pager
```

Se o instance profile nao puder chamar as APIs EC2, use o procedimento manual
da secao 9.

### ETL sem execucao ou com falha

- Verifique se o agendamento esta `ENABLED`:
  `aws scheduler get-schedule --name essencia-lake-dev-daily-etl --region $Region`.
- Veja as execucoes do Step Functions:
  `aws stepfunctions list-executions --state-machine-arn <arn> --region $Region`.
- Veja os logs das Lambdas no CloudWatch.
- Se a Lambda `mysql-collector` nao alcancar S3/Secrets Manager, confirme as
  rotas privadas para o NAT, o gateway ativo e a regra de DNS citada na secao
  10.4.

## Template legado

`cloudformation.yml` e o template monolito anterior do projeto. Ele cria uma
VPC `10.0.0.0/20` com duas sub-redes publicas em `us-east-1a`/`us-east-1b`,
dois managers e quatro workers `t3.large`, dois EIPs, sem gateway dedicado, sem
failover, sem volumes EBS de dados e sem Data Lake. As AZs sao fixas, portanto o
template so funciona em `us-east-1`.

Ele nao faz parte da arquitetura alvo e nao deve ser usado em novos deploys.
Mantenha-o apenas como referencia historica; a arquitetura atual esta nos
templates `01` a `05`.
