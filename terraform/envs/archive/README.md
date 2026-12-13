# Архив форм кластеров

Здесь лежат 16 исторических `*.tfvars` из старого плоского `terraform/`. Они
оставлены как справка о том, какие стенды существовали и какие цифры с них
сняты (`docs/CDC_APPLY_SPEED_AWS_PLAN.md`), но **не подключены ни к одному
корневому конфигу**: это не готовые к запуску формы. Рабочие формы —
`envs/arm-article`, `envs/fast-x86`, `envs/build`, `envs/one-node`.

Четыре формы перенесены в рабочие каталоги и в архив не входят:
`cdc-limits4-arm.tfvars` → `envs/arm-article`, `cdc-limits2-r7a.tfvars` →
`envs/fast-x86`, `cdc-build.tfvars` → `envs/build`, `cdc-as1.tfvars` →
`envs/one-node`.

## Что в архиве

| Файл | cluster | src / rep / cli | Почему в архиве |
|---|---|---|---|
| `cdc-as2.tfvars` | htap-as2 | m7g.2xlarge / m7g.2xlarge / m7g.xlarge | Ранний arm-стенд; заменён `arm-article`. |
| `cdc-as2-small.tfvars` | htap-as2 | m7g.2xlarge / m7g.2xlarge / m7g.xlarge | Практически дубль `cdc-as2.tfvars`. |
| `cdc-as2-build.tfvars` | htap-as2 | m7g.2xlarge / c7g.8xlarge / m7g.xlarge | arm-сборка на реплике; сборка теперь отдельная форма `build`. |
| `cdc-as3.tfvars` | htap-as3 | m7i.8xlarge / r7a.2xlarge / m7i.4xlarge | Базовый x86-стенд, поглощён `fast-x86`. |
| `cdc-as3-big.tfvars` | htap-as3 | m7i.24xlarge / r7a.2xlarge / m7i.8xlarge | Saturation-ресайз; одноразовая форма. |
| `cdc-as3-big-rep4x.tfvars` | htap-as3 | m7i.24xlarge / r7a.4xlarge / m7i.8xlarge | Saturation с большой репликой. |
| `cdc-as4.tfvars` | htap-as4 | m7g.2xlarge / m7g.2xlarge / m7g.xlarge | Повторение железа статьи; заменён `arm-article`. |
| `cdc-as5.tfvars` | htap-as5 | m7g.2xlarge / m7g.2xlarge / m7g.xlarge + 100 GiB на rep | Единственная форма с `extra_volumes`; пример для новых форм. |
| `cdc-limits.tfvars` | htap-cdc | m7i.8xlarge / r7i.2xlarge / m7i.4xlarge | Исходный кластер limits. |
| `cdc-limits-1000.tfvars` | htap-cdc | m7i.8xlarge / r7i.2xlarge / m7i.4xlarge | Вариант limits с другим throughput реплики. |
| `cdc-limits2.tfvars` | htap-cdc2 | m7i.8xlarge / r7i.2xlarge / m7i.4xlarge | До замены реплики на r7a.2xlarge; в `fast-x86` взята версия r7a. |
| `cdc-limits2-r7a4x.tfvars` | htap-cdc2 | m7i.8xlarge / r7a.4xlarge / m7i.4xlarge | Реплика 4xlarge для saturation. |
| `cdc-limits2-big.tfvars` | htap-cdc2 | m7i.24xlarge / r7a.2xlarge / m7i.8xlarge | Saturation-ресайз стенда S3. |
| `cdc-limits3.tfvars` | htap-cdc3 | m7i.8xlarge / r7i.2xlarge / m7i.4xlarge | Третий стенд, в замерах не использовался. |
| `cdc-limits-pr17.tfvars` | htap-cdc-pr17 | m7i.2xlarge / m7i.2xlarge / m7i.xlarge | Стенд под PR17; прошлая серия замеров. |
| `cdc-limits-pr17-big.tfvars` | htap-cdc-pr17 | m7i.8xlarge / m7i.2xlarge / m7i.4xlarge | То же с большим источником. |

## Что помнить при переносе формы из архива

1. Создайте каталог `envs/<новая-форма>/` и скопируйте туда `main.tf`,
   `variables.tf`, `outputs.tf`, `backend.tf` из любой рабочей формы:
   ```bash
   mkdir -p envs/my-shape
   cp envs/fast-x86/{main.tf,variables.tf,outputs.tf,backend.tf} envs/my-shape/
   cp envs/archive/cdc-as3-big.tfvars envs/my-shape/terraform.tfvars
   ```
2. В `terraform.tfvars` задайте `cluster` (уникальный в аккаунте и регионе),
   `arch` (`amd64` или `arm64`) и узлы `nodes`. Исторический `ami_id` можно
   оставить как пин или удалить — тогда возьмётся новейший Ubuntu 24.04 нужной
   архитектуры.
3. Запускайте через `make plan ENV=my-shape TF_WORKSPACE=<workspace>`;
   `ssh_cidrs` и `key_name` обязательны и в архивных файлах их нет.

## Важно

- Имена `cluster` в архиве пересекаются с рабочими формами: `htap-cdc2`
  (`fast-x86`, `cdc-limits2*`), `htap-cdc4` (`arm-article`), `htap-cdcbuild`
  (`build`), `htap-as1` (`one-node`). В одном аккаунте и регионе два стенда с
  одинаковым `cluster` одновременно не поднимутся: имена security group и тегов
  совпадут. Либо меняйте `cluster`, либо запускайте по одному.
- В архивных файлах сохранены исторические AMI: `ami-04766a25e3caffdc1`
  (arm64) и `ami-0b9493369813fed42` (x86_64). Это единственное место в
  репозитории, где ещё встречаются жёстко заданные AMI; рабочие формы их не
  используют.
- Старые цифры в `docs/` относятся именно к этим формам; при переносе формы в
  рабочую не меняйте машины и диски, иначе сравнение потеряет смысл.