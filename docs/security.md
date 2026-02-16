markdown
# Реализованные меры безопасности

## 1. Защита от SQL-инъекций

### Уязвимый код
```python
query = f"SELECT * FROM users WHERE username = '{username}'"  # ЭТО ПЛОХО!
Безопасный код
python
cursor.execute("SELECT * FROM users WHERE username = %s", (username,))  # ЭТО ХОРОШО!
2. Хэширование паролей
python
def hash_password(password):
    return hashlib.sha256(password.encode()).hexdigest()
3. Роли
Роль	Что может
admin	ВСЁ
manager	Управлять заказами
auditor	Только смотреть
customer	Только свои заказы
4. RLS (Row Level Security)
Пользователь видит только свои заказы:

sql
CREATE POLICY orders_self ON orders
    FOR SELECT
    USING (user_id = current_setting('app.current_user_id')::INTEGER);
5. Аудит
Все изменения логируются: кто, когда, что изменил.

6. Защита от брутфорса
После 3 неудачных попыток - блокировка на 5 минут.

7. Транзакции
sql
SELECT * FROM products WHERE id = 1 FOR UPDATE;  -- блокировка товара