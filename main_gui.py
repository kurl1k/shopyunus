import tkinter as tk
from tkinter import ttk, messagebox
import psycopg2
import psycopg2.extras
from datetime import datetime
import hashlib
import re


# ==================== КЛАСС ДЛЯ РАБОТЫ С БД ====================
class Database:
    def __init__(self):
        self.conn_params = {
            'host': 'localhost',
            'port': '5432',
            'dbname': 'shop',
            'user': 'postgres',
            'password': 'postgres'
        }

    def execute(self, query, params=None):
        conn = None
        try:
            conn = psycopg2.connect(**self.conn_params)
            cursor = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cursor.execute(query, params or ())
            conn.commit()
            try:
                return cursor.fetchall()
            except:
                return []
        except Exception as e:
            print(f"Ошибка БД: {e}")
            return None
        finally:
            if conn:
                conn.close()


# ==================== КЛАСС ДЛЯ БЕЗОПАСНОСТИ ====================
class Security:
    @staticmethod
    def hash_password(password):
        """Хэширование пароля (защита от кражи базы)"""
        return hashlib.sha256(password.encode()).hexdigest()

    @staticmethod
    def validate_email(email):
        """Проверка email"""
        pattern = r'^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'
        return re.match(pattern, email) is not None

    @staticmethod
    def validate_password(password):
        """Проверка сложности пароля"""
        if len(password) < 6:
            return False, "Пароль должен быть минимум 6 символов"
        if not re.search(r'[A-Z]', password):
            return False, "Пароль должен содержать заглавную букву"
        if not re.search(r'[0-9]', password):
            return False, "Пароль должен содержать цифру"
        return True, "OK"

    @staticmethod
    def sanitize_input(text):
        """Очистка ввода от SQL-инъекций"""
        dangerous = ["'", '"', ';', '--', '/*', '*/']
        for d in dangerous:
            text = text.replace(d, '')
        return text


# ==================== ОКНО РЕГИСТРАЦИИ ====================
class RegisterWindow:
    def __init__(self, parent):
        self.parent = parent
        self.window = tk.Toplevel(parent)
        self.window.title("📝 Регистрация")
        self.window.geometry("400x500")
        self.window.configure(bg='#2c3e50')
        self.window.transient(parent)
        self.window.grab_set()
        self.db = Database()
        self.security = Security()

        self.setup_ui()

    def setup_ui(self):
        # Заголовок
        tk.Label(
            self.window,
            text="СОЗДАНИЕ АККАУНТА",
            font=('Arial', 16, 'bold'),
            bg='#2c3e50',
            fg='white'
        ).pack(pady=20)

        # Форма
        frame = tk.Frame(self.window, bg='#34495e', padx=30, pady=20)
        frame.pack(pady=10)

        # Имя
        tk.Label(frame, text="Полное имя:", bg='#34495e', fg='white').grid(row=0, column=0, sticky='w', pady=5)
        self.name_entry = tk.Entry(frame, width=30, font=('Arial', 11))
        self.name_entry.grid(row=1, column=0, pady=(0, 10))

        # Email
        tk.Label(frame, text="Email:", bg='#34495e', fg='white').grid(row=2, column=0, sticky='w', pady=5)
        self.email_entry = tk.Entry(frame, width=30, font=('Arial', 11))
        self.email_entry.grid(row=3, column=0, pady=(0, 10))

        # Логин
        tk.Label(frame, text="Логин:", bg='#34495e', fg='white').grid(row=4, column=0, sticky='w', pady=5)
        self.login_entry = tk.Entry(frame, width=30, font=('Arial', 11))
        self.login_entry.grid(row=5, column=0, pady=(0, 10))

        # Пароль
        tk.Label(frame, text="Пароль:", bg='#34495e', fg='white').grid(row=6, column=0, sticky='w', pady=5)
        self.pass_entry = tk.Entry(frame, width=30, font=('Arial', 11), show="*")
        self.pass_entry.grid(row=7, column=0, pady=(0, 10))

        # Подтверждение пароля
        tk.Label(frame, text="Подтвердите пароль:", bg='#34495e', fg='white').grid(row=8, column=0, sticky='w', pady=5)
        self.pass2_entry = tk.Entry(frame, width=30, font=('Arial', 11), show="*")
        self.pass2_entry.grid(row=9, column=0, pady=(0, 20))

        # Кнопки
        btn_frame = tk.Frame(frame, bg='#34495e')
        btn_frame.grid(row=10, column=0, pady=10)

        tk.Button(
            btn_frame,
            text="✅ Зарегистрироваться",
            bg='#27ae60',
            fg='white',
            font=('Arial', 11, 'bold'),
            padx=15,
            pady=8,
            bd=0,
            cursor='hand2',
            command=self.register
        ).pack(side='left', padx=5)

        tk.Button(
            btn_frame,
            text="❌ Отмена",
            bg='#e74c3c',
            fg='white',
            font=('Arial', 11, 'bold'),
            padx=15,
            pady=8,
            bd=0,
            cursor='hand2',
            command=self.window.destroy
        ).pack(side='left', padx=5)

        # Правила пароля
        rules = tk.Frame(self.window, bg='#2c3e50')
        rules.pack(pady=10)

        tk.Label(
            rules,
            text="Требования к паролю:",
            bg='#2c3e50',
            fg='#f1c40f',
            font=('Arial', 10, 'bold')
        ).pack()

        tk.Label(
            rules,
            text="• Минимум 6 символов\n• Хотя бы одна заглавная буква\n• Хотя бы одна цифра",
            bg='#2c3e50',
            fg='#bdc3c7',
            justify='left'
        ).pack()

    def register(self):
        # Получаем данные
        name = self.name_entry.get().strip()
        email = self.email_entry.get().strip()
        login = self.login_entry.get().strip()
        password = self.pass_entry.get()
        password2 = self.pass2_entry.get()

        # Валидация
        if not all([name, email, login, password, password2]):
            messagebox.showerror("Ошибка", "Заполните все поля!")
            return

        # Проверка email
        if not self.security.validate_email(email):
            messagebox.showerror("Ошибка", "Некорректный email!")
            return

        # Проверка пароля
        valid, msg = self.security.validate_password(password)
        if not valid:
            messagebox.showerror("Ошибка", msg)
            return

        if password != password2:
            messagebox.showerror("Ошибка", "Пароли не совпадают!")
            return

        # Очистка от инъекций
        login = self.security.sanitize_input(login)
        name = self.security.sanitize_input(name)

        # Хэширование пароля
        password_hash = self.security.hash_password(password)

        try:
            # Проверка существования логина
            check = self.db.execute(
                "SELECT id FROM users WHERE username = %s",
                (login,)
            )

            if check:
                messagebox.showerror("Ошибка", "Логин уже занят!")
                return

            # Создание пользователя
            self.db.execute("""
                INSERT INTO users (username, password_hash, email, full_name, role)
                VALUES (%s, %s, %s, %s, 'customer')
            """, (login, password_hash, email, name))

            messagebox.showinfo("Успех", "Регистрация прошла успешно!\nТеперь можно войти.")
            self.window.destroy()

        except Exception as e:
            messagebox.showerror("Ошибка БД", str(e))


# ==================== ОКНО ВХОДА ====================
class LoginWindow:
    def __init__(self):
        self.window = tk.Tk()
        self.window.title("🛒 Магазин - Вход")
        self.window.geometry("400x500")
        self.window.configure(bg='#2c3e50')
        self.window.eval('tk::PlaceWindow . center')
        self.db = Database()
        self.security = Security()

        self.setup_ui()

    def setup_ui(self):
        # Заголовок
        tk.Label(
            self.window,
            text="🛍️ PREMIUM SHOP",
            font=('Arial', 22, 'bold'),
            bg='#2c3e50',
            fg='white'
        ).pack(pady=40)

        # Форма входа
        frame = tk.Frame(self.window, bg='#34495e', padx=30, pady=30)
        frame.pack(pady=10)

        # Логин
        tk.Label(frame, text="Логин:", bg='#34495e', fg='white', font=('Arial', 11)).grid(row=0, column=0, sticky='w',
                                                                                          pady=5)
        self.login_entry = tk.Entry(frame, width=25, font=('Arial', 11))
        self.login_entry.grid(row=1, column=0, pady=(0, 15))

        # Пароль
        tk.Label(frame, text="Пароль:", bg='#34495e', fg='white', font=('Arial', 11)).grid(row=2, column=0, sticky='w',
                                                                                           pady=5)
        self.password_entry = tk.Entry(frame, width=25, show="*", font=('Arial', 11))
        self.password_entry.grid(row=3, column=0, pady=(0, 20))

        # Кнопка входа
        tk.Button(
            frame,
            text="🔑 ВОЙТИ",
            bg='#27ae60',
            fg='white',
            font=('Arial', 12, 'bold'),
            padx=30,
            pady=8,
            bd=0,
            cursor='hand2',
            command=self.login
        ).grid(row=4, column=0, pady=10)

        # Кнопка регистрации
        tk.Button(
            frame,
            text="📝 РЕГИСТРАЦИЯ",
            bg='#3498db',
            fg='white',
            font=('Arial', 11),
            padx=20,
            pady=5,
            bd=0,
            cursor='hand2',
            command=self.open_register
        ).grid(row=5, column=0, pady=5)

        # Тестовые данные
        info_frame = tk.Frame(self.window, bg='#2c3e50')
        info_frame.pack(pady=20)

        tk.Label(
            info_frame,
            text="Тестовые входы:",
            bg='#2c3e50',
            fg='#f1c40f',
            font=('Arial', 10, 'bold')
        ).pack()

        tk.Label(
            info_frame,
            text="👑 admin / admin123",
            bg='#2c3e50',
            fg='white'
        ).pack()

        tk.Label(
            info_frame,
            text="👤 customer1 / customer123",
            bg='#2c3e50',
            fg='white'
        ).pack()

        self.password_entry.bind('<Return>', lambda e: self.login())

    def open_register(self):
        RegisterWindow(self.window)

    def login(self):
        username = self.login_entry.get().strip()
        password = self.password_entry.get()

        if not username or not password:
            messagebox.showerror("Ошибка", "Введите логин и пароль!")
            return

        # Очистка от инъекций
        username = self.security.sanitize_input(username)

        # Хэширование пароля
        password_hash = self.security.hash_password(password)

        try:
            # Поиск пользователя в БД
            result = self.db.execute("""
                SELECT id, username, full_name, role 
                FROM users 
                WHERE username = %s AND password_hash = %s AND is_active = true
            """, (username, password_hash))

            if result and len(result) > 0:
                user = result[0]
                # Обновляем время последнего входа
                self.db.execute(
                    "UPDATE users SET last_login = NOW() WHERE id = %s",
                    (user['id'],)
                )
                self.window.destroy()
                app = ShopApp(user)
                app.run()
            else:
                messagebox.showerror("Ошибка", "Неверный логин или пароль!")

        except Exception as e:
            messagebox.showerror("Ошибка БД", str(e))

    def run(self):
        self.window.mainloop()


# ==================== ГЛАВНОЕ ОКНО МАГАЗИНА ====================
class ShopApp:
    def __init__(self, user):
        self.user = user
        self.db = Database()

        self.window = tk.Tk()
        self.window.title(f"🛍️ PREMIUM SHOP - {user['full_name']}")
        self.window.geometry("1000x600")
        self.window.configure(bg='#ecf0f1')
        self.window.eval('tk::PlaceWindow . center')

        self.setup_ui()
        self.load_products()

    def setup_ui(self):
        # Верхнее меню
        menu = tk.Frame(self.window, bg='#34495e', height=50)
        menu.pack(fill='x')

        tk.Label(
            menu,
            text="🛒 PREMIUM SHOP",
            bg='#34495e',
            fg='white',
            font=('Arial', 16, 'bold')
        ).pack(side='left', padx=20, pady=10)

        # Инфо о пользователе
        role_colors = {'admin': '#e74c3c', 'manager': '#f39c12', 'customer': '#27ae60', 'auditor': '#3498db'}
        tk.Label(
            menu,
            text=f"👤 {self.user['full_name']} ({self.user['role']})",
            bg='#34495e',
            fg=role_colors.get(self.user['role'], 'white'),
            font=('Arial', 11, 'bold')
        ).pack(side='right', padx=20, pady=10)

        # Кнопка выхода
        tk.Button(
            menu,
            text="🚪 Выйти",
            bg='#e74c3c',
            fg='white',
            bd=0,
            padx=15,
            cursor='hand2',
            command=self.logout
        ).pack(side='right', padx=10, pady=10)  # <-- ИСПРАВЛЕНО!

        # Панель поиска
        search_frame = tk.Frame(self.window, bg='#ecf0f1')
        search_frame.pack(fill='x', padx=20, pady=10)

        tk.Label(
            search_frame,
            text="🔍 Поиск:",
            bg='#ecf0f1',
            font=('Arial', 11)
        ).pack(side='left')

        self.search_entry = tk.Entry(search_frame, width=40, font=('Arial', 11))
        self.search_entry.pack(side='left', padx=10)

        tk.Button(
            search_frame,
            text="Найти",
            bg='#3498db',
            fg='white',
            bd=0,
            padx=20,
            command=self.search_products
        ).pack(side='left')

        # Контейнер для товаров
        self.products_container = tk.Frame(self.window, bg='#ecf0f1')
        self.products_container.pack(fill='both', expand=True, padx=20, pady=10)

    def load_products(self, search=None):
        # Очищаем контейнер
        for widget in self.products_container.winfo_children():
            widget.destroy()

        # Получаем товары из БД
        if search:
            products = self.db.execute("""
                SELECT * FROM products 
                WHERE name ILIKE %s 
                ORDER BY id LIMIT 12
            """, (f'%{search}%',))
        else:
            products = self.db.execute("SELECT * FROM products ORDER BY id LIMIT 12")

        if not products:
            tk.Label(
                self.products_container,
                text="😢 Товары не найдены",
                bg='#ecf0f1',
                font=('Arial', 14)
            ).pack(pady=50)
            return

        # Сетка товаров
        row = 0
        col = 0
        for product in products:
            # Карточка товара
            card = tk.Frame(
                self.products_container,
                bg='white',
                relief='ridge',
                bd=2,
                padx=15,
                pady=10
            )
            card.grid(row=row, column=col, padx=10, pady=10, sticky='nsew')

            # Название
            tk.Label(
                card,
                text=product['name'],
                bg='white',
                font=('Arial', 12, 'bold'),
                wraplength=200
            ).pack()

            # Цена
            tk.Label(
                card,
                text=f"${product['price']}",
                bg='white',
                fg='#27ae60',
                font=('Arial', 16, 'bold')
            ).pack(pady=5)

            # Наличие
            if product['quantity'] > 0:
                tk.Label(
                    card,
                    text=f"✓ В наличии: {product['quantity']} шт.",
                    bg='white',
                    fg='#27ae60'
                ).pack()
            else:
                tk.Label(
                    card,
                    text="✗ Нет в наличии",
                    bg='white',
                    fg='#e74c3c'
                ).pack()

            # Кнопка покупки
            if self.user['role'] in ['admin', 'customer'] and product['quantity'] > 0:
                tk.Button(
                    card,
                    text="🛒 Купить",
                    bg='#3498db',
                    fg='white',
                    bd=0,
                    padx=20,
                    cursor='hand2',
                    command=lambda p=product: self.buy_product(p)
                ).pack(pady=5)

            col += 1
            if col > 2:
                col = 0
                row += 1

        # Настройка колонок
        for i in range(3):
            self.products_container.grid_columnconfigure(i, weight=1)

    def search_products(self):
        term = self.search_entry.get()
        self.load_products(term)

    def buy_product(self, product):
        # Просто демо-покупка
        if messagebox.askyesno("Подтверждение", f"Купить {product['name']} за ${product['price']}?"):
            messagebox.showinfo("Успех", "✅ Товар куплен! (демо-режим)")

    def logout(self):
        self.window.destroy()
        login = LoginWindow()
        login.run()

    def run(self):
        self.window.mainloop()


# ==================== ЗАПУСК ====================
if __name__ == "__main__":
    app = LoginWindow()
    app.run()